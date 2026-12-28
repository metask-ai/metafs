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

    // 2. Make workspace checkpoint: depth = 2 with onto = .base MUST be rejected explicitly.
    try repo.writeWsFile(gpa, io, "feat.txt", "forked feature\n");
    var ckpt = try git.createCheckpoint(gpa, io, repo.env, "n_exp", 1, &b0.base_commit_sha, "hidden ckpt");
    defer ckpt.deinit(gpa);

    try std.testing.expectError(
        error.ForkOntoBaseForbidden,
        git.exportBranch(gpa, io, repo.env, .{
            .onto = .base,
            .branch = "metafs/fork-task",
            .message = "forbidden base export",
        }, 2, b0.public_base_sha, b0.base_commit_sha),
    );

    // Export with onto = .head flattens cleanly onto public_base_sha.
    var exp1 = try git.exportBranch(gpa, io, repo.env, .{
        .onto = .head,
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
        .overwrite_ref = true,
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

test "rollback preserves unchanged file inode and mtime while bumping restored file mtime" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    const b0 = try git.freezeBase(gpa, io, repo.env, "n_rb_cow", repo.host_path, head_sha, null);

    const unchanged_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "src", "main.zig" });
    defer gpa.free(unchanged_abs);
    const modified_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "README.md" });
    defer gpa.free(modified_abs);

    // Pin an older mtime on the unchanged file so any rewrite/bump would immediately show up.
    const old_ts: Io.Timestamp = .fromNanoseconds(1_700_000_000_123_456_000);
    try Dir.cwd().setTimestamps(io, unchanged_abs, .{
        .follow_symlinks = false,
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = old_ts },
    });
    // Refresh index stat entry for unchanged file via checkpoint/add before rollback.
    var c0 = try git.createCheckpoint(gpa, io, repo.env, "n_rb_cow", 1, &b0.base_commit_sha, "warm");
    defer c0.deinit(gpa);

    const before_unchanged = try Dir.cwd().statFile(io, unchanged_abs, .{ .follow_symlinks = false });
    try repo.writeWsFile(gpa, io, "README.md", "dirty edit to roll back\n");
    try repo.writeWsFile(gpa, io, "added_to_remove.txt", "gone\n");
    const future_artifact_ns: i128 = @as(i128, @intCast(Io.Clock.real.now(io).toNanoseconds())) + 5_000_000_000;

    var rb = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{
            .target_commit_sha = &c0.commit_sha,
            .artifact_max_mtime_ns = future_artifact_ns,
        },
        &.{},
        git.default_ephemeral_patterns,
    );
    defer rb.deinit(gpa);

    const after_unchanged = try Dir.cwd().statFile(io, unchanged_abs, .{ .follow_symlinks = false });
    try std.testing.expectEqual(before_unchanged.inode, after_unchanged.inode);
    try std.testing.expectEqual(before_unchanged.mtime.toNanoseconds(), after_unchanged.mtime.toNanoseconds());

    const after_modified = try Dir.cwd().statFile(io, modified_abs, .{ .follow_symlinks = false });
    try std.testing.expect(@as(i128, @intCast(after_modified.mtime.toNanoseconds())) > future_artifact_ns);
    const mod_bytes = try Dir.cwd().readFileAlloc(io, modified_abs, gpa, .limited(1024));
    defer gpa.free(mod_bytes);
    try std.testing.expectEqualStrings("hello\n", mod_bytes);
    try std.testing.expectEqual(@as(u64, 1), rb.tracked_restored);
    try std.testing.expectEqual(@as(u64, 1), rb.untracked_deleted);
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

        try std.testing.expectError(
            error.SymlinkEscape,
            git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, &.{}),
        );
        const victim_after = try Dir.cwd().readFileAlloc(io, victim_file, gpa, .limited(64));
        defer gpa.free(victim_after);
        try std.testing.expectEqualStrings("MUST_SURVIVE", victim_after);
    }

    // 2. Tracked file replaced by directory containing files -> rejected instead of recursive delete.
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

        try std.testing.expectError(
            error.UnexpectedDirectory,
            git.rollbackWorkspace(gpa, io, repo.env, .{ .target_commit_sha = &b0.base_commit_sha }, &.{}, &.{}),
        );
        const keep_after = try Dir.cwd().readFileAlloc(io, keep_abs, gpa, .limited(64));
        defer gpa.free(keep_after);
        try std.testing.expectEqualStrings("DO_NOT_DELETE", keep_after);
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

test "detectNestedGitDirs finds nested .git dir and submodule .git file without following symlinks" {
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
    var saw_clone = false;
    var saw_submod = false;
    for (nested) |p| {
        if (std.mem.eql(u8, p, "agent_clone")) saw_clone = true;
        if (std.mem.eql(u8, p, "vendor/submod")) saw_submod = true;
    }
    try std.testing.expect(saw_clone and saw_submod);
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

test "detectNestedGitDirsFiltered skips ignored and exact dirs on segment boundaries" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Should be skipped by skip_fn.
    try tmp.dir.createDirPath(io, "ws/ignored_dir/.git");
    try tmp.dir.createDirPath(io, "ws/ignored_parent/child/.git");

    // Should be skipped by skip_exact_dirs.
    try tmp.dir.createDirPath(io, "ws/target/.git");
    try tmp.dir.createDirPath(io, "ws/target/nested/.git");
    try tmp.dir.createDirPath(io, "ws/vendor/cached/.git");

    // Must NOT be skipped (segment boundary check + unignored nested repos).
    try tmp.dir.createDirPath(io, "ws/target_keep/.git");
    try tmp.dir.createDirPath(io, "ws/agent_clone/.git");
    try tmp.dir.createDirPath(io, "ws/vendor/submod");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/vendor/submod/.git", .data = "gitdir: ../../.git/modules/submod\n" });

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);
    const ws_abs = try Dir.path.join(gpa, &.{ root_abs, "ws" });
    defer gpa.free(ws_abs);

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

    const nested = try git.detectNestedGitDirsFiltered(gpa, io, ws_abs, SkipCtx.shouldSkip, &skip_ctx, &skip_exact);
    defer git.freeStringSlice(gpa, nested);

    try std.testing.expectEqual(@as(usize, 3), nested.len);
    try std.testing.expect(containsStr(nested, "target_keep"));
    try std.testing.expect(containsStr(nested, "agent_clone"));
    try std.testing.expect(containsStr(nested, "vendor/submod"));
    try std.testing.expect(!containsStr(nested, "ignored_dir"));
    try std.testing.expect(!containsStr(nested, "ignored_parent/child"));
    try std.testing.expect(!containsStr(nested, "target"));
    try std.testing.expect(!containsStr(nested, "target/nested"));
    try std.testing.expect(!containsStr(nested, "vendor/cached"));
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
}

test "ephemeral_excludes handles empty workspace and all-empty normalized patterns" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    const empty_tree_sha = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";

    // Empty workspace with ephemeral excludes exits 0 and hashes to the empty tree.
    {
        var env = repo.env;
        env.ephemeral_excludes = &.{ "build/", "target/", "cmake-build-*" };
        var add_res = try git.runGitAddAll(gpa, io, env);
        defer add_res.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), add_res.exit_code);

        const tree_sha = try git.currentWorkTreeSha(gpa, io, env);
        try std.testing.expectEqualStrings(empty_tree_sha, &tree_sha);
    }

    // All-empty normalized patterns fall back cleanly to `git add -A`.
    {
        try repo.writeWsFile(gpa, io, "hello.txt", "world\n");
        var env = repo.env;
        env.ephemeral_excludes = &.{ "", "./", "/" };
        const tree_sha = try git.currentWorkTreeSha(gpa, io, env);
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

test "exportBranch blocks rebasing/bisecting branches in host and linked worktree (incl. relative gitdir)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "app.txt", "v0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "v0" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;

    try repo.copyHostToWs(gpa, io);
    _ = try git.freezeBase(gpa, io, repo.env, "n_reb", repo.host_path, head_sha, null);
    try repo.writeWsFile(gpa, io, "app.txt", "v1\n");

    // Create target branches so rebase/bisect guards are exercised even against existing refs.
    for ([_][]const u8{ "metafs/reb1", "metafs/reb2", "metafs/bis1", "metafs/wt-rel" }) |br| {
        try runChecked(gpa, io, repo.host_path, &.{ "git", "branch", br, "HEAD" });
    }

    // Detach host HEAD so symbolic-ref -q HEAD returns 1 (only marker files protect the branch).
    try runChecked(gpa, io, repo.host_path, &.{ "git", "checkout", "--detach", "HEAD" });

    // 1. Host rebase-merge/head-name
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

    // 2. Host rebase-apply/head-name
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

    // 3. Host BISECT_START
    const bs_file = try Dir.path.join(gpa, &.{ repo.git_dir, "BISECT_START" });
    defer gpa.free(bs_file);
    try Dir.cwd().writeFile(io, .{ .sub_path = bs_file, .data = "metafs/bis1\n" });
    try std.testing.expectError(
        error.CannotOverwriteHostHead,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/bis1", .message = "x", .overwrite_ref = true }, 1, head_sha, head_sha),
    );
    Dir.cwd().deleteFile(io, bs_file) catch {};

    // 4. Linked worktree with relative `gitdir:` file and detached HEAD markers.
    const linked_wt = try Dir.path.join(gpa, &.{ repo.root_path, "linked_wt" });
    defer gpa.free(linked_wt);
    try runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "add", "--detach", linked_wt, "HEAD" });
    defer runChecked(gpa, io, repo.host_path, &.{ "git", "worktree", "remove", "--force", linked_wt }) catch {};

    const linked_dot_git = try Dir.path.join(gpa, &.{ linked_wt, ".git" });
    defer gpa.free(linked_dot_git);
    const dot_git_raw = try Dir.cwd().readFileAlloc(io, linked_dot_git, gpa, .limited(4096));
    defer gpa.free(dot_git_raw);
    const wt_git_dir_abs = std.mem.trim(u8, std.mem.trimStart(u8, std.mem.trim(u8, dot_git_raw, " \t\r\n"), "gitdir:"), " \t\r\n");

    const marker_prefix = "/host/.git/";
    const suffix_idx = std.mem.indexOf(u8, wt_git_dir_abs, marker_prefix) orelse return error.TestUnexpectedResult;
    const rel_gitdir = try std.fmt.allocPrint(gpa, "gitdir: ../host/.git/{s}\n", .{wt_git_dir_abs[suffix_idx + marker_prefix.len ..]});
    defer gpa.free(rel_gitdir);
    try Dir.cwd().writeFile(io, .{ .sub_path = linked_dot_git, .data = rel_gitdir });

    // 4a. rebase-merge/head-name in linked worktree
    const wt_rm = try Dir.path.join(gpa, &.{ wt_git_dir_abs, "rebase-merge" });
    defer gpa.free(wt_rm);
    try Dir.cwd().createDirPath(io, wt_rm);
    const wt_rm_head = try Dir.path.join(gpa, &.{ wt_rm, "head-name" });
    defer gpa.free(wt_rm_head);
    try Dir.cwd().writeFile(io, .{ .sub_path = wt_rm_head, .data = "refs/heads/metafs/wt-rel\n" });
    try std.testing.expectError(
        error.CannotOverwriteCheckedOutBranch,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/wt-rel", .message = "x", .overwrite_ref = true }, 1, head_sha, head_sha),
    );
    Dir.cwd().deleteFile(io, wt_rm_head) catch {};
    Dir.cwd().deleteDir(io, wt_rm) catch {};

    // 4b. rebase-apply/head-name in linked worktree
    const wt_ra = try Dir.path.join(gpa, &.{ wt_git_dir_abs, "rebase-apply" });
    defer gpa.free(wt_ra);
    try Dir.cwd().createDirPath(io, wt_ra);
    const wt_ra_head = try Dir.path.join(gpa, &.{ wt_ra, "head-name" });
    defer gpa.free(wt_ra_head);
    try Dir.cwd().writeFile(io, .{ .sub_path = wt_ra_head, .data = "refs/heads/metafs/wt-rel\n" });
    try std.testing.expectError(
        error.CannotOverwriteCheckedOutBranch,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/wt-rel", .message = "x", .overwrite_ref = true }, 1, head_sha, head_sha),
    );
    Dir.cwd().deleteFile(io, wt_ra_head) catch {};
    Dir.cwd().deleteDir(io, wt_ra) catch {};

    // 4c. BISECT_START in linked worktree
    const wt_bs = try Dir.path.join(gpa, &.{ wt_git_dir_abs, "BISECT_START" });
    defer gpa.free(wt_bs);
    try Dir.cwd().writeFile(io, .{ .sub_path = wt_bs, .data = "metafs/wt-rel\n" });
    try std.testing.expectError(
        error.CannotOverwriteCheckedOutBranch,
        git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/wt-rel", .message = "x", .overwrite_ref = true }, 1, head_sha, head_sha),
    );
    Dir.cwd().deleteFile(io, wt_bs) catch {};

    // Once markers clear, export succeeds.
    var exported = try git.exportBranch(gpa, io, repo.env, .{ .onto = .head, .branch = "metafs/wt-rel", .message = "ok", .overwrite_ref = true }, 1, head_sha, head_sha);
    defer exported.deinit(gpa);
    try std.testing.expectEqualStrings("refs/heads/metafs/wt-rel", exported.branch_ref);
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
) !void {
    // 1. Diff equivalence (both stat_only = true and false).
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
    }

    // 2. Cleanliness equivalence against slow diff.
    var slow_stat = try git.checkpoint.diffWorkspaceSlow(gpa, io, repo.env, parent_sha, true);
    defer slow_stat.deinit(gpa);
    const clean = try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &parent_sha);
    try std.testing.expectEqual(slow_stat.summary.files_changed == 0, clean);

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
    try assertFsckClean(gpa, io, repo.git_dir);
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

test "index_fast eq 1: racy-git same-second equal-byte overwrite" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "racy.txt", "AAAA\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq1", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    const idx_st = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    try repo.writeWsFile(gpa, io, "racy.txt", "BBBB\n");
    const racy_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "racy.txt" });
    defer gpa.free(racy_abs);
    try Dir.cwd().setTimestamps(io, racy_abs, .{
        .follow_symlinks = false,
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = idx_st.mtime },
    });

    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq1", .index_fast_dirty, .tier1_inplace);
}

test "index_fast eq 2: deleted tracked file and deleted tracked subdirectory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "keep.txt", "keep\n");
    try repo.writeHostFile(gpa, io, "gone.txt", "gone\n");
    try repo.writeHostFile(gpa, io, "sub/a.txt", "a\n");
    try repo.writeHostFile(gpa, io, "sub/b.txt", "b\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq2", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    const gone_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "gone.txt" });
    defer gpa.free(gone_abs);
    const sub_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "sub" });
    defer gpa.free(sub_abs);
    try Dir.cwd().deleteFile(io, gone_abs);
    try Dir.cwd().deleteTree(io, sub_abs);

    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq2", .index_fast_dirty, .tier2_incremental);
}

test "index_fast eq 3: file <-> symlink typechanges and symlink target edit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "f_to_l", "regular\n");
    const l_to_f_host = try Dir.path.join(gpa, &.{ repo.host_path, "l_to_f" });
    defer gpa.free(l_to_f_host);
    try Dir.cwd().symLink(io, "target_a", l_to_f_host, .{});
    const l_edit_host = try Dir.path.join(gpa, &.{ repo.host_path, "l_edit" });
    defer gpa.free(l_edit_host);
    try Dir.cwd().symLink(io, "old_target", l_edit_host, .{});
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq3", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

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

    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq3", .index_fast_dirty, .tier2_incremental);
}

test "index_fast eq 4: mode-only changes 0644 <-> 0755 and 0645 staying 100644 per S_IXUSR" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "to_exec.sh", "#!/bin/sh\necho hi\n");
    try repo.writeHostFile(gpa, io, "to_plain.sh", "#!/bin/sh\necho lo\n");
    try repo.writeHostFile(gpa, io, "oth_exec.txt", "keep 100644\n");
    const to_plain_host = try Dir.path.join(gpa, &.{ repo.host_path, "to_plain.sh" });
    defer gpa.free(to_plain_host);
    try setMode(io, to_plain_host, 0o755);
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq4", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    const to_exec_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "to_exec.sh" });
    defer gpa.free(to_exec_ws);
    const to_plain_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "to_plain.sh" });
    defer gpa.free(to_plain_ws);
    const oth_exec_ws = try Dir.path.join(gpa, &.{ repo.ws_path, "oth_exec.txt" });
    defer gpa.free(oth_exec_ws);

    try setMode(io, to_exec_ws, 0o755);
    try setMode(io, to_plain_ws, 0o644);
    try setMode(io, oth_exec_ws, 0o645);

    // Confirm index_fast marks exactly 2 dirty entries (0645 stays clean / 100644).
    {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(!scan.needs_fallback);
        try std.testing.expectEqual(@as(usize, 2), scan.dirty.len);
        for (scan.dirty) |d| {
            try std.testing.expectEqual(git.index_fast.DirtyKind.mode_only, d.kind);
        }
    }

    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq4", .index_fast_dirty, .tier1_inplace);
}

test "index_fast eq 5: Tier 1 git tree sort-order corner case (foo, foo-bar, foo.txt, foo/inner.txt, foo0)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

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
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq5", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    // Mutate existing files across root and nested dir so Tier 1 rewrites both trees.
    try repo.writeWsFile(gpa, io, "foo/inner.txt", "inner updated\n");
    try repo.writeWsFile(gpa, io, "foo-bar", "dash updated\n");
    try repo.writeWsFile(gpa, io, "foo.txt", "dot updated\n");
    try repo.writeWsFile(gpa, io, "foo0", "zero updated\n");
    try repo.writeWsFile(gpa, io, "dir/foo", "file updated\n");

    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq5", .index_fast_dirty, .tier1_inplace);

    // Verify root TREE cache-tree was updated accurately in-place.
    var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
    defer parsed.deinit(gpa);
    try std.testing.expect(parsed.root_tree_sha != null);
    const wt_res = try git.runExtGit(gpa, io, repo.env, &.{"write-tree"}, false);
    defer allocatorFreeRes(gpa, wt_res);
    const expected_tree = git.parseShaHex(wt_res.stdout).?;
    const cached_hex = std.fmt.bytesToHex(parsed.root_tree_sha.?, .lower);
    try std.testing.expectEqualSlices(u8, &expected_tree, &cached_hex);
}

fn allocatorFreeRes(gpa: std.mem.Allocator, res: git.RunResult) void {
    var r = res;
    r.deinit(gpa);
}

test "index_fast eq 6: nested .gitignore rules, negation !keep.txt, and .gitignore edit fallback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, ".gitignore", "logs/*\n!logs/keep.txt\nbuild/\n");
    try repo.writeHostFile(gpa, io, "sub/.gitignore", "*.tmp\n!important.tmp\n");
    try repo.writeHostFile(gpa, io, "src/app.zig", "pub fn a() void {}\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq6", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    // Ignored dir + negated file inside logs/* + nested subdir ignore/negation.
    try repo.writeWsFile(gpa, io, "build/out.o", "ignored\n");
    try repo.writeWsFile(gpa, io, "logs/drop.log", "ignored\n");
    try repo.writeWsFile(gpa, io, "logs/keep.txt", "kept\n");
    try repo.writeWsFile(gpa, io, "sub/noise.tmp", "ignored\n");
    try repo.writeWsFile(gpa, io, "sub/important.tmp", "kept\n");

    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq6a", .slow_fallback, .tier3_slow_fallback);

    // Editing .gitignore must force fallback (needs_fallback = true).
    try repo.writeWsFile(gpa, io, "sub/.gitignore", "*.tmp\n");
    {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(scan.needs_fallback);
    }
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq6b", .git_ls_fast, .tier3_slow_fallback);
}

test "index_fast eq 7: ephemeral_excludes (top-level build/, nested out/cache, sibling out/keep.txt)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "main.zig", "pub fn main() void {}\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    repo.env.ephemeral_excludes = &.{ "build/", "out/cache" };
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq7", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    try repo.writeWsFile(gpa, io, "build/artifact.o", "eph\n");
    try repo.writeWsFile(gpa, io, "out/cache/item.bin", "nested eph\n");
    try repo.writeWsFile(gpa, io, "out/keep.txt", "tracked sibling\n");

    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq7", .slow_fallback, .tier3_slow_fallback);
}

test "index_fast eq 8: special characters in filenames (spaces, [a], *, ?)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "has space.txt", "s0\n");
    try repo.writeHostFile(gpa, io, "bracket[a].txt", "b0\n");
    try repo.writeHostFile(gpa, io, "star*.txt", "st0\n");
    try repo.writeHostFile(gpa, io, "quest?.txt", "q0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq8", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    try repo.writeWsFile(gpa, io, "has space.txt", "s1\n");
    try repo.writeWsFile(gpa, io, "bracket[a].txt", "b1\n");
    try repo.writeWsFile(gpa, io, "star*.txt", "st1\n");
    try repo.writeWsFile(gpa, io, "quest?.txt", "q1\n");

    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq8", .index_fast_dirty, .tier1_inplace);
}

test "index_fast eq 9: idempotent empty checkpoint and touched-but-identical file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "same.txt", "identical\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq9", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    // 1. Completely untouched workspace (Tier 0).
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    {
        var c0 = try git.createCheckpoint(gpa, io, repo.env, "n_eq9", 0, &b0.base_commit_sha, "empty");
        defer c0.deinit(gpa);
        try std.testing.expect(c0.unchanged);
        try std.testing.expectEqual(@as(u64, 0), c0.files_changed);
        try std.testing.expectEqual(git.CheckpointTier.tier0_clean, c0.tier);
    }

    // 2. Rewrite with identical bytes and future mtime so stat cache misses (Tier 1 actual_changed == 0).
    const same_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "same.txt" });
    defer gpa.free(same_abs);
    const idx_st = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    const later = Io.Timestamp.fromNanoseconds(idx_st.mtime.toNanoseconds() + 5_000_000_000);
    try repo.writeWsFile(gpa, io, "same.txt", "identical\n");
    try Dir.cwd().setTimestamps(io, same_abs, .{
        .follow_symlinks = false,
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = later },
    });

    const idx_bytes_before = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(idx_bytes_before);
    const idx_mtime_before = idx_st.mtime.toNanoseconds();

    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    {
        var d_stat = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, true);
        defer d_stat.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 0), d_stat.summary.files_changed);
        var d_full = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, false);
        defer d_full.deinit(gpa);
        try std.testing.expectEqual(@as(u64, 0), d_full.summary.files_changed);
    }
    const idx_bytes_after = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(idx_bytes_after);
    const idx_st_after = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    try std.testing.expectEqualSlices(u8, idx_bytes_before, idx_bytes_after);
    try std.testing.expectEqual(idx_mtime_before, idx_st_after.mtime.toNanoseconds());

    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq9", .index_fast_clean, .tier0_clean);
}

test "index_fast eq 10: post-rollback TREE validity and anti-stale bumped_mtime_ns preservation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "src/a.txt", "v0\n");
    try repo.writeHostFile(gpa, io, "src/b.txt", "b0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq10", repo.host_path, head_sha, null);

    try repo.writeWsFile(gpa, io, "src/a.txt", "dirty\n");
    try repo.writeWsFile(gpa, io, "scratch.txt", "remove\n");

    const now_ns: i128 = @intCast(Io.Clock.real.now(io).toNanoseconds());
    const future_artifact_ns: i128 = now_ns + 10_000_000_000;

    var rb = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{
            .target_commit_sha = &b0.base_commit_sha,
            .artifact_max_mtime_ns = future_artifact_ns,
        },
        &.{},
        git.default_ephemeral_patterns,
    );
    defer rb.deinit(gpa);

    // 1. Anti-stale bumped_mtime_ns preserved on restored file.
    const a_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "src", "a.txt" });
    defer gpa.free(a_abs);
    const a_st = try Dir.cwd().statFile(io, a_abs, .{ .follow_symlinks = false });
    try std.testing.expect(@as(i128, @intCast(a_st.mtime.toNanoseconds())) > future_artifact_ns);

    // 2. Valid TREE cache-tree in index (entry_count == tracked count, root SHA == target tree SHA).
    var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
    defer parsed.deinit(gpa);
    const root_tc = parsed.tree_cache.get("").?;
    try std.testing.expectEqual(@as(i32, @intCast(parsed.entries.len)), root_tc.entry_count);
    try std.testing.expect(parsed.root_tree_sha != null);
    const cached_hex = std.fmt.bytesToHex(parsed.root_tree_sha.?, .lower);
    try std.testing.expectEqualSlices(u8, &b0.base_tree_sha, &cached_hex);

    // 3. Fast path reports clean diff and zero dirty entries right after rollback.
    var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
    defer scan.deinit(gpa);
    try std.testing.expect(!scan.needs_fallback);
    try std.testing.expectEqual(@as(usize, 0), scan.dirty.len);
    try std.testing.expect(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha));
    try assertFsckClean(gpa, io, repo.git_dir);
}

test "index_fast eq 11: unmerged, corrupt, and missing index fallback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "f.txt", "hello\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    _ = try git.freezeBase(gpa, io, repo.env, "n_eq11", repo.host_path, head_sha, null);

    // 1. Corrupt trailer byte -> parseIndex returns null, diffWorkspace falls back cleanly.
    const orig_idx = try Dir.cwd().readFileAlloc(io, repo.index_path, gpa, .limited(1024 * 1024));
    defer gpa.free(orig_idx);
    const corrupt_idx = try gpa.dupe(u8, orig_idx);
    defer gpa.free(corrupt_idx);
    corrupt_idx[corrupt_idx.len - 1] ^= 0xFF;
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = corrupt_idx });
    try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);

    // 2. Corrupt magic header -> parseIndex returns null, diffWorkspace falls back and matches slow error.
    @memcpy(corrupt_idx[0..4], "NOPE");
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = corrupt_idx });
    try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
    try std.testing.expectError(error.GitFailed, git.diffWorkspace(gpa, io, repo.env, &head_sha, true));
    try std.testing.expectError(error.GitFailed, git.checkpoint.diffWorkspaceSlow(gpa, io, repo.env, head_sha, true));

    // 3. Missing index -> parseIndex returns null, diffWorkspace still matches slow path.
    try Dir.cwd().deleteFile(io, repo.index_path);
    try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
    var missing_diff = try git.diffWorkspace(gpa, io, repo.env, &head_sha, true);
    defer missing_diff.deinit(gpa);
    try std.testing.expectEqual(git.DiffTier.slow_fallback, missing_diff.tier);
    var missing_slow = try git.checkpoint.diffWorkspaceSlow(gpa, io, repo.env, head_sha, true);
    defer missing_slow.deinit(gpa);
    try std.testing.expectEqual(missing_slow.summary, missing_diff.summary);

    // 4. Unmerged stage entry -> parseIndex returns null.
    try Dir.cwd().writeFile(io, .{ .sub_path = repo.index_path, .data = orig_idx });
    var blob_res = try git.runBareGit(gpa, io, repo.git_dir, &.{ "rev-parse", "HEAD:f.txt" }, true, null);
    defer blob_res.deinit(gpa);
    const blob_sha = git.parseShaHex(blob_res.stdout).?;
    const info = try std.fmt.allocPrint(gpa, "100644 {s} 1\tf.txt\n100644 {s} 2\tf.txt\n", .{ &blob_sha, &blob_sha });
    defer gpa.free(info);
    var ui = try git.runExtGitWithStdin(gpa, io, repo.env, &.{ "update-index", "--index-info" }, info, false);
    defer ui.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ui.exit_code);
    try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
    try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &head_sha)));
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

test "index_fast eq 12: >256 dirty and >256 untracked caps fall back cleanly to Tier 3" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. >256 dirty tracked files.
    {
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
        const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq12d", repo.host_path, head_sha, null);
        try ensureValidTreeCache(gpa, io, repo.env);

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
        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq12d", .git_ls_fast, .tier3_slow_fallback);
    }

    // 2. >256 untracked files.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);

        try repo.writeHostFile(gpa, io, "keep.txt", "v0\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
        const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
        try repo.copyHostToWs(gpa, io);
        const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq12u", repo.host_path, head_sha, null);
        try ensureValidTreeCache(gpa, io, repo.env);

        var i: usize = 0;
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
        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq12u", .slow_fallback, .tier3_slow_fallback);
    }
}

test "index_fast eq 13: v3 index (skip-worktree) rejected and falls back cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "a.txt", "v0\n");
    try repo.writeHostFile(gpa, io, "b.txt", "b0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq13", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    // Setting skip-worktree upgrades the index header to DIRC v3.
    var sw = try git.runExtGit(gpa, io, repo.env, &.{ "update-index", "--skip-worktree", "a.txt" }, false);
    defer sw.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), sw.exit_code);
    try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);

    try repo.writeWsFile(gpa, io, "b.txt", "b1\n");
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq13", .git_ls_fast, .tier3_slow_fallback);
}

test "index_fast eq 14: partial TREE invalidation (root_tree_sha == null, sibling subtree -1)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "a/one.txt", "a0\n");
    try repo.writeHostFile(gpa, io, "b/two.txt", "b0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq14", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    // Update `a/one.txt` in index without `write-tree`, invalidating root and `a` while leaving `b` cached.
    try repo.writeWsFile(gpa, io, "a/one.txt", "a1\n");
    var ui = try git.runExtGit(gpa, io, repo.env, &.{ "update-index", "a/one.txt" }, false);
    defer ui.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ui.exit_code);
    {
        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        try std.testing.expect(parsed.root_tree_sha == null);
        const root_tc = parsed.tree_cache.get("").?;
        try std.testing.expectEqual(@as(i32, -1), root_tc.entry_count);
        const a_tc = parsed.tree_cache.get("a").?;
        try std.testing.expectEqual(@as(i32, -1), a_tc.entry_count);
        const b_tc = parsed.tree_cache.get("b").?;
        try std.testing.expectEqual(@as(i32, 1), b_tc.entry_count);
        try std.testing.expect(!git.index_fast.isTier1Eligible(repo.env, &parsed, &.{}));
    }

    try repo.writeWsFile(gpa, io, "b/two.txt", "b1\n");
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq14", .git_ls_fast, .tier3_slow_fallback);
}

test "index_fast eq 15: interleaved files and subdir entries (src/a.txt, src/b/x.txt, src/c.txt)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);

    try repo.writeHostFile(gpa, io, "src/a.txt", "a0\n");
    try repo.writeHostFile(gpa, io, "src/b/x.txt", "x0\n");
    try repo.writeHostFile(gpa, io, "src/c.txt", "c0\n");
    try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
    try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
    const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq15", repo.host_path, head_sha, null);
    try ensureValidTreeCache(gpa, io, repo.env);

    try repo.writeWsFile(gpa, io, "src/a.txt", "a1\n");
    try repo.writeWsFile(gpa, io, "src/b/x.txt", "x1\n");
    try repo.writeWsFile(gpa, io, "src/c.txt", "c1\n");
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq15", .index_fast_dirty, .tier1_inplace);
}

test "index_fast eq 16: core.autocrlf=true matches slow reference" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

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

    // 1. Rewrite with CRLF matching committed LF blob + bumped mtime so stat cache misses.
    const line_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "line.txt" });
    defer gpa.free(line_abs);
    const idx_st = try Dir.cwd().statFile(io, repo.index_path, .{ .follow_symlinks = false });
    const later = Io.Timestamp.fromNanoseconds(idx_st.mtime.toNanoseconds() + 5_000_000_000);
    try repo.writeWsFile(gpa, io, "line.txt", "alpha\r\nbeta\r\n");
    try Dir.cwd().setTimestamps(io, line_abs, .{
        .follow_symlinks = false,
        .access_timestamp = .unchanged,
        .modify_timestamp = .{ .new = later },
    });
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq16a", null, null);

    // 2. Real content change with CRLF endings.
    try repo.writeWsFile(gpa, io, "line.txt", "alpha\r\ngamma\r\n");
    try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq16b", null, null);
}

test "index_fast eq 17: v3 intent-to-add rejected, bracket ephemeral_excludes fallback, and color.ui=always/diff.external immunity" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Part A: `git add -N` creates a DIRC v3 index with CE_INTENT_TO_ADD (0x2000).
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);

        try repo.writeHostFile(gpa, io, "a.txt", "v0\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
        const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
        try repo.copyHostToWs(gpa, io);
        const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq17a", repo.host_path, head_sha, null);
        try ensureValidTreeCache(gpa, io, repo.env);

        try repo.writeWsFile(gpa, io, "ita.txt", "intent-content\n");
        var ita = try git.runExtGit(gpa, io, repo.env, &.{ "add", "-N", "ita.txt" }, false);
        defer ita.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), ita.exit_code);

        // Both index_fast and Method B index scanner must reject CE_INTENT_TO_ADD.
        try std.testing.expect(git.index_fast.parseIndex(gpa, io, repo.env) == null);
        const base_scan = git.base.inspectIndexFile(gpa, io, repo.index_path);
        try std.testing.expect(base_scan.has_unknown_mandatory_ext);

        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq17a", null, .tier3_slow_fallback);
    }

    // Part B: bracket glob in `ephemeral_excludes` triggers fallback so matching files stay excluded.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);

        try repo.writeHostFile(gpa, io, "src.txt", "v0\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
        const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
        try repo.copyHostToWs(gpa, io);
        const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq17b", repo.host_path, head_sha, null);
        try ensureValidTreeCache(gpa, io, repo.env);

        repo.env.ephemeral_excludes = &.{"tmp[0-9]"};
        try repo.writeWsFile(gpa, io, "tmp3", "ephemeral-artifact\n");
        try repo.writeWsFile(gpa, io, "keep.txt", "tracked-new\n");

        var parsed = git.index_fast.parseIndex(gpa, io, repo.env).?;
        defer parsed.deinit(gpa);
        var scan = try git.index_fast.scanWorkTree(gpa, io, repo.env, &parsed);
        defer scan.deinit(gpa);
        try std.testing.expect(scan.needs_fallback);

        try assertDiffAndCheckpointEquivalence(gpa, io, &repo, b0.base_commit_sha, "eq17b", .slow_fallback, .tier3_slow_fallback);
    }

    // Part C: `color.ui=always` and `diff.external` in host `.git/config` do not break `diffWorkspace`.
    {
        var repo = try TestRepo.init(gpa, io);
        defer repo.deinit(gpa);

        try repo.writeHostFile(gpa, io, "src.txt", "line1\n");
        try runChecked(gpa, io, repo.host_path, &.{ "git", "add", "." });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "commit", "-m", "base" });
        const head_sha = (try git.readHeadSha(gpa, io, repo.host_path, repo.git_dir, null)).?;
        try repo.copyHostToWs(gpa, io);
        const b0 = try git.freezeBase(gpa, io, repo.env, "n_eq17c", repo.host_path, head_sha, null);
        try ensureValidTreeCache(gpa, io, repo.env);

        try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "color.ui", "always" });
        try runChecked(gpa, io, repo.host_path, &.{ "git", "config", "diff.external", "/nonexistent/must-not-execute" });

        try repo.writeWsFile(gpa, io, "src.txt", "line1\nline2\n");
        var stat_res = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, true);
        defer stat_res.deinit(gpa);
        try std.testing.expectEqual(git.DiffTier.index_fast_dirty, stat_res.tier);
        try std.testing.expectEqual(@as(u64, 1), stat_res.summary.files_changed);
        try std.testing.expectEqual(@as(u64, 1), stat_res.summary.additions);
        try std.testing.expect(std.mem.indexOfScalar(u8, stat_res.patch, 0x1b) == null);

        var full_res = try git.diffWorkspace(gpa, io, repo.env, &b0.base_commit_sha, false);
        defer full_res.deinit(gpa);
        try std.testing.expectEqual(git.DiffTier.index_fast_dirty, full_res.tier);
        try std.testing.expect(std.mem.indexOf(u8, full_res.patch, "+line2") != null);
        try std.testing.expect(std.mem.indexOfScalar(u8, full_res.patch, 0x1b) == null);

        // `isWorkTreeCleanAgainst` must also ignore `diff.external`.
        try std.testing.expect(!(try git.isWorkTreeCleanAgainst(gpa, io, repo.env, &b0.base_commit_sha)));
    }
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

test "v2: refs formatters, pinRefCas, unpinRefCas, deleteNodeRefsAtomic, renameRefCreateThenDelete, and reachability" {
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
        const r_mig = try git.refs.formatMigratedPinRef(gpa, "ws_old", 4);
        defer gpa.free(r_mig);

        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/base", r_base);
        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/head", r_head);
        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/branch/7", r_br);
        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/cursor", r_cur);
        try std.testing.expectEqualStrings("refs/metafs/nodes/ws_01/cursor-next", r_cnext);
        try std.testing.expectEqualStrings("refs/metafs/pins/rel/v1", r_pin);
        try std.testing.expectEqualStrings("refs/metafs/pins/migrated-ws_old-ckpt-4", r_mig);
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

    // Populate node refs + old pin-2 ref for renameRefCreateThenDelete
    const old_pin_ref = "refs/metafs/nodes/ws_a/pin-2";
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

    try git.updateRefCas(gpa, io, repo.git_dir, old_pin_ref, orphan_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, base_a, head_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, head_a, orphan_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, cur_a, head_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, cnext_a, orphan_sha, git.zero_sha, null);
    try git.updateRefCas(gpa, io, repo.git_dir, base_b, head_sha, git.zero_sha, null);

    // renameRefCreateThenDelete creates new ref then deletes old ref (and is idempotent on retry)
    try git.refs.renameRefCreateThenDelete(gpa, io, repo.git_dir, old_pin_ref, new_br_ref, orphan_sha, null);
    try std.testing.expect((try git.refs.readRefIfExists(gpa, io, repo.git_dir, old_pin_ref, null)) == null);
    try std.testing.expectEqual(orphan_sha, (try git.refs.readRefIfExists(gpa, io, repo.git_dir, new_br_ref, null)).?);
    try git.refs.renameRefCreateThenDelete(gpa, io, repo.git_dir, old_pin_ref, new_br_ref, orphan_sha, null);
    // Conflicting destination fails with CasMismatch
    try std.testing.expectError(error.CasMismatch, git.refs.renameRefCreateThenDelete(gpa, io, repo.git_dir, old_pin_ref, new_br_ref, head_sha, null));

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

test "v2: rollbackWorkspace clean_ignored deletes post_clone_ignored while preserving seeds and ephemeral" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "ws_rb_ci", repo.host_path, head_sha, null);

    try repo.writeWsFile(gpa, io, ".env.local", "KEEP=1\n");
    try repo.writeWsFile(gpa, io, "vendor_cache/dep.dat", "DELETE_IGNORED\n");
    try repo.writeWsFile(gpa, io, "build/app.o", "KEEP_EPHEM\n");

    var dry = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true, .dry_run = true },
        &.{".env.local"},
        git.default_ephemeral_patterns,
    );
    defer dry.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), dry.post_clone_ignored_deleted);
    try std.testing.expectEqual(@as(u64, 0), dry.post_clone_ignored_preserved);
    try std.testing.expectEqual(@as(u64, 1), dry.seeds_preserved);
    try std.testing.expectEqual(@as(u64, 1), dry.ephemeral_preserved);

    const ignored_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "vendor_cache", "dep.dat" });
    defer gpa.free(ignored_abs);
    const seed_abs = try Dir.path.join(gpa, &.{ repo.ws_path, ".env.local" });
    defer gpa.free(seed_abs);
    const build_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "build", "app.o" });
    defer gpa.free(build_abs);

    try std.testing.expect(git.runner.pathExistsNoFollow(io, ignored_abs));

    var real = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .clean_ignored = true, .dry_run = false },
        &.{".env.local"},
        git.default_ephemeral_patterns,
    );
    defer real.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), real.post_clone_ignored_deleted);
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, ignored_abs));
    try std.testing.expect(git.runner.pathExistsNoFollow(io, seed_abs));
    try std.testing.expect(git.runner.pathExistsNoFollow(io, build_abs));
}

test "v2: exportBranch from immutable snapshot commit and tree without touching workspace index" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);

    const b0 = try git.freezeBase(gpa, io, repo.env, "ws_expsnap", repo.host_path, head_sha, null);
    try repo.writeWsFile(gpa, io, "snap.txt", "immutable\n");
    var c1 = try git.createCheckpoint(gpa, io, repo.env, "ws_expsnap", 1, &b0.base_commit_sha, "snap c1");
    defer c1.deinit(gpa);

    // Export with empty work_tree/index_file proves zero workspace access.
    const bare_env: git.GitEnv = .{
        .git_dir = repo.git_dir,
        .work_tree = "",
        .index_file = "",
    };

    var exp_commit = try git.exportBranch(gpa, io, bare_env, .{
        .onto = .head,
        .branch = "metafs/from-commit",
        .message = "export immutable commit",
        .source_commit_sha = c1.commit_sha,
    }, 1, head_sha, b0.base_commit_sha);
    defer exp_commit.deinit(gpa);
    try std.testing.expectEqual(c1.tree_sha, exp_commit.tree_sha);
    try std.testing.expectEqual(head_sha, exp_commit.parent_sha);

    var exp_tree = try git.exportBranch(gpa, io, bare_env, .{
        .onto = .head,
        .branch = "custom/from-tree",
        .message = "export immutable tree",
        .allow_branch_namespace = true,
        .source_tree_sha = c1.tree_sha,
    }, 1, head_sha, b0.base_commit_sha);
    defer exp_tree.deinit(gpa);
    try std.testing.expectEqual(c1.tree_sha, exp_tree.tree_sha);

    // Missing tree SHA fails cleanly with SnapshotNotFound.
    try std.testing.expectError(
        error.SnapshotNotFound,
        git.exportBranch(gpa, io, bare_env, .{
            .onto = .head,
            .branch = "metafs/bad-tree",
            .message = "bad",
            .source_tree_sha = [_]u8{'a'} ** 40,
        }, 1, head_sha, b0.base_commit_sha),
    );
}

test "v1.0: rollbackWorkspace preserves target-tracked file that is currently untracked with identical content" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var repo = try TestRepo.init(gpa, io);
    defer repo.deinit(gpa);
    const head_sha = try setupBaseRepo(&repo, gpa, io);
    try repo.copyHostToWs(gpa, io);
    const b0 = try git.freezeBase(gpa, io, repo.env, "ws_rb_untracked_match", repo.host_path, head_sha, null);

    // Drop README.md from the workspace index only (keeping identical content on disk),
    // so README.md appears in `untracked_set` while also existing in `target_map`.
    var rm_idx = try git.runExtGit(gpa, io, repo.env, &.{ "rm", "--cached", "README.md" }, false);
    defer rm_idx.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), rm_idx.exit_code);

    const readme_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "README.md" });
    defer gpa.free(readme_abs);
    const expected_bytes = try Dir.cwd().readFileAlloc(io, readme_abs, gpa, .limited(4096));
    defer gpa.free(expected_bytes);

    // Also drop a second target-tracked file after modifying it, or add a normal untracked file to delete.
    try repo.writeWsFile(gpa, io, "truly_untracked.txt", "bye\n");
    const untracked_abs = try Dir.path.join(gpa, &.{ repo.ws_path, "truly_untracked.txt" });
    defer gpa.free(untracked_abs);

    var dry = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .dry_run = true },
        &.{},
        git.default_ephemeral_patterns,
    );
    defer dry.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), dry.untracked_deleted);
    try std.testing.expectEqual(@as(u64, 0), dry.tracked_deleted);

    var real = try git.rollbackWorkspace(
        gpa,
        io,
        repo.env,
        .{ .target_commit_sha = &b0.base_commit_sha, .dry_run = false },
        &.{},
        git.default_ephemeral_patterns,
    );
    defer real.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 1), real.untracked_deleted);
    try std.testing.expectEqual(@as(u64, 0), real.tracked_deleted);

    try std.testing.expect(git.runner.pathExistsNoFollow(io, readme_abs));
    const after_bytes = try Dir.cwd().readFileAlloc(io, readme_abs, gpa, .limited(4096));
    defer gpa.free(after_bytes);
    try std.testing.expectEqualStrings(expected_bytes, after_bytes);
    try std.testing.expect(!git.runner.pathExistsNoFollow(io, untracked_abs));

    // Confirm README.md is tracked again in the workspace index (matching target commit).
    var ls_res = try git.runExtGit(gpa, io, repo.env, &.{ "ls-files", "--error-unmatch", "README.md" }, true);
    defer ls_res.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), ls_res.exit_code);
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
    while (r_iter < 20 or pctx.iters.load(.acquire) < start_iters + 4) : (r_iter += 1) {
        const got = try git.refs.readRefIfExists(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_live/r0", null);
        try std.testing.expect(got != null);
        try std.testing.expectEqual(head_sha, got.?);

        const listed = try git.refs.listMetafsRefs(gpa, io, repo.git_dir, "refs/metafs/nodes/ws_live/", null);
        defer git.refs.freeRefEntries(gpa, listed);
        try std.testing.expectEqual(live_count, listed.len);
        if (r_iter > 100) break;
    }
    try std.testing.expect(pctx.iters.load(.acquire) > start_iters);

    // Phase 2: deleteNodeRefsAtomic must converge and leave zero leaked refs under pack-refs churn.
    pctx.recreate_live.store(false, .release);
    const del_count: usize = 6;
    for (0..2) |round| {
        const node_id = try std.fmt.allocPrint(gpa, "ws_del_{d}", .{round});
        defer gpa.free(node_id);
        for (0..del_count) |i| {
            const ref_name = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/{s}/r{d}", .{ node_id, i });
            defer gpa.free(ref_name);
            try git.updateRefCas(gpa, io, repo.git_dir, ref_name, head_sha, git.zero_sha, null);
        }

        const deleted = try git.refs.deleteNodeRefsAtomic(gpa, io, repo.git_dir, node_id, null);
        defer git.refs.freeRefEntries(gpa, deleted);
        try std.testing.expectEqual(del_count, deleted.len);

        const prefix = try std.fmt.allocPrint(gpa, "refs/metafs/nodes/{s}/", .{node_id});
        defer gpa.free(prefix);
        var chk = try git.runBareGit(gpa, io, repo.git_dir, &.{ "for-each-ref", prefix }, true, null);
        defer chk.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), chk.exit_code);
        try std.testing.expectEqualStrings("", std.mem.trim(u8, chk.stdout, " \t\r\n"));
    }
}

