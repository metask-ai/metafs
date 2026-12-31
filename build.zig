const std = @import("std");
const builtin = @import("builtin");

comptime {
    const required: std.SemanticVersion = .{ .major = 0, .minor = 16, .patch = 0 };
    if (builtin.zig_version.major != required.major or
        builtin.zig_version.minor != required.minor or
        builtin.zig_version.patch != required.patch)
    {
        @compileError(std.fmt.comptimePrint(
            "MetaFS requires Zig {d}.{d}.{d} (see .zigversion), found {d}.{d}.{d}",
            .{
                required.major,
                required.minor,
                required.patch,
                builtin.zig_version.major,
                builtin.zig_version.minor,
                builtin.zig_version.patch,
            },
        ));
    }
}

fn isCwdBuildRoot(b: *std.Build) bool {
    const io = b.graph.io;
    const root_real = b.build_root.handle.realPathFileAlloc(io, ".", b.allocator) catch return false;
    const cwd_real = std.Io.Dir.cwd().realPathFileAlloc(io, ".", b.allocator) catch return false;
    return std.mem.eql(u8, root_real, cwd_real);
}

/// Uses a cwd-relative LazyPath when `zig build` runs from the build root so pure-C static
/// archives (`libsqlite3.a` / `sqlite3.o`) hash without the workspace's absolute path prefix and
/// reuse 100% across MetaFS CoW workspaces (`warm_dirs: [".zig-cache"]`), falling back cleanly to
/// `b.path(sub_path)` for out-of-root invocations.
fn cRelPath(b: *std.Build, cwd_is_root: bool, sub_path: []const u8) std.Build.LazyPath {
    return if (cwd_is_root) .{ .cwd_relative = sub_path } else b.path(sub_path);
}

fn trimTrailingPathSep(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and (p[end - 1] == '/' or (builtin.os.tag == .windows and p[end - 1] == '\\'))) : (end -= 1) {}
    return p[0..end];
}

fn pathSegEql(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    return std.mem.eql(u8, trimTrailingPathSep(a), trimTrailingPathSep(b));
}

fn buildSanitizedTestPath(b: *std.Build) ?[]const u8 {
    const raw_path = b.graph.environ_map.get("PATH") orelse return null;
    const git_shim_dir = b.graph.environ_map.get("METAFS_GIT_SHIM_DIR") orelse "";
    const zig_shim_dir = b.graph.environ_map.get("METAFS_ZIG_SHIM_DIR") orelse "";
    const real_git = b.graph.environ_map.get("METAFS_GIT_SHIM_REAL_GIT") orelse "";
    const real_git_dir = if (real_git.len > 0) (std.Io.Dir.path.dirname(real_git) orelse "") else "";
    const real_zig = b.graph.environ_map.get("METAFS_ZIG_SHIM_REAL") orelse
        (b.graph.environ_map.get("METAFS_ZIG_SHIM_REAL_ZIG") orelse "");
    const real_zig_dir = if (real_zig.len > 0) (std.Io.Dir.path.dirname(real_zig) orelse "") else "";
    const path_delim: u8 = if (builtin.os.tag == .windows) ';' else ':';

    var buf: std.ArrayList(u8) = .empty;
    var changed = false;
    var has_real_git_dir = false;
    var has_real_zig_dir = false;
    var it = std.mem.splitScalar(u8, raw_path, path_delim);
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (pathSegEql(seg, git_shim_dir) or pathSegEql(seg, zig_shim_dir)) {
            changed = true;
            continue;
        }
        if (std.mem.indexOf(u8, seg, "/.metafs/shims") != null or
            std.mem.indexOf(u8, seg, "\\.metafs\\shims") != null)
        {
            changed = true;
            continue;
        }
        if (pathSegEql(seg, real_git_dir)) has_real_git_dir = true;
        if (pathSegEql(seg, real_zig_dir)) has_real_zig_dir = true;
        if (buf.items.len > 0) buf.append(b.allocator, path_delim) catch return null;
        buf.appendSlice(b.allocator, seg) catch return null;
    }
    if (real_git_dir.len > 0 and !has_real_git_dir) {
        changed = true;
        if (buf.items.len > 0) buf.append(b.allocator, path_delim) catch return null;
        buf.appendSlice(b.allocator, real_git_dir) catch return null;
    }
    if (real_zig_dir.len > 0 and !has_real_zig_dir) {
        changed = true;
        if (buf.items.len > 0) buf.append(b.allocator, path_delim) catch return null;
        buf.appendSlice(b.allocator, real_zig_dir) catch return null;
    }
    return if (changed) buf.items else null;
}

const stripped_test_git_env_keys: []const []const u8 = &.{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
    "GIT_CEILING_DIRECTORIES",
    "GIT_CONFIG",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_PARAMETERS",
    "GIT_LITERAL_PATHSPECS",
    "GIT_GLOB_PATHSPECS",
    "GIT_NOGLOB_PATHSPECS",
    "GIT_ICASE_PATHSPECS",
    "GIT_OPTIONAL_LOCKS",
};

fn isStrippedTestGitEnvKey(key: []const u8) bool {
    for (stripped_test_git_env_keys) |k| {
        if (std.mem.eql(u8, key, k)) return true;
    }
    return std.mem.startsWith(u8, key, "GIT_CONFIG_KEY_") or
        std.mem.startsWith(u8, key, "GIT_CONFIG_VALUE_");
}

fn configureTestRunEnv(b: *std.Build, run_step: *std.Build.Step.Run, clean_path: ?[]const u8) void {
    if (clean_path) |cp| {
        run_step.setEnvironmentVariable("PATH", cp);
    }
    var it = b.graph.environ_map.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "METAFS_LEDGER_TRACE")) continue;
        if (std.mem.startsWith(u8, key, "METAFS_") or isStrippedTestGitEnvKey(key)) {
            run_step.removeEnvironmentVariable(key);
        }
    }
}

pub fn build(b: *std.Build) void {
    const cwd_is_root = isCwdBuildRoot(b);
    const clean_test_path = buildSanitizedTestPath(b);

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const git_commit_opt = b.option([]const u8, "git-commit", "Git commit SHA embedded in --version");
    const git_commit: []const u8 = if (git_commit_opt) |c| blk: {
        const trimmed = std.mem.trim(u8, c, " \t\r\n");
        break :blk if (trimmed.len > 0) trimmed else "unknown";
    } else blk: {
        var rc: u8 = 0;
        const out = b.runAllowFail(
            &.{ "git", "rev-parse", "--short=12", "HEAD" },
            &rc,
            .ignore,
        ) catch break :blk "unknown";
        if (rc != 0) break :blk "unknown";
        const trimmed = std.mem.trim(u8, out, " \t\r\n");
        break :blk if (trimmed.len > 0) trimmed else "unknown";
    };
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "git_commit", git_commit);

    // Strict unidirectional module DAG:
    //   core          -> std only
    //   sqlite_lib    -> standalone static C archive (vendor/sqlite3/sqlite3.c, compiled once)
    //   store/cow/git -> core (+ sqlite_lib linked into store)
    //   cli           -> core, store, cow, git
    //   metafs exe    -> cli, core (links libc + sqlite_lib transitively via store)
    const core_mod = b.addModule("core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    core_mod.addOptions("build_options", build_options);
    // Scopes Zig module root manifests to this workspace path so CoW-seeded `.zig-cache` from a
    // still-live workspace never serves stale Zig test/exe artifacts across workspaces.
    core_mod.addIncludePath(b.path("src"));

    // Note: SQLite checks `#ifdef SQLITE_ENABLE_FTS5`, so `-DSQLITE_ENABLE_FTS5=0`
    // would actually *enable* FTS5. Use `-USQLITE_ENABLE_FTS5` to keep it disabled.
    const sqlite_cflags: []const []const u8 = &.{
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_OMIT_LOAD_EXTENSION=1",
        "-USQLITE_ENABLE_FTS5",
        "-DSQLITE_DQS=0",
    };
    const sqlite_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sqlite_mod.addIncludePath(cRelPath(b, cwd_is_root, "vendor/sqlite3"));
    sqlite_mod.addCSourceFile(.{
        .file = cRelPath(b, cwd_is_root, "vendor/sqlite3/sqlite3.c"),
        .flags = sqlite_cflags,
    });
    const sqlite_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "sqlite3",
        .root_module = sqlite_mod,
    });

    const store_mod = b.addModule("store", .{
        .root_source_file = b.path("src/store/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "core", .module = core_mod },
        },
    });
    store_mod.addIncludePath(b.path("vendor/sqlite3"));
    store_mod.linkLibrary(sqlite_lib);

    const cow_mod = b.addModule("cow", .{
        .root_source_file = b.path("src/cow/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "core", .module = core_mod },
        },
    });

    const git_mod = b.addModule("git", .{
        .root_source_file = b.path("src/git/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "core", .module = core_mod },
        },
    });

    const cli_mod = b.addModule("cli", .{
        .root_source_file = b.path("src/cli/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "core", .module = core_mod },
            .{ .name = "store", .module = store_mod },
            .{ .name = "cow", .module = cow_mod },
            .{ .name = "git", .module = git_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "metafs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "core", .module = core_mod },
                .{ .name = "cli", .module = cli_mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run metafs");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests and parallel E2E suites");
    const test_unit_step = b.step("test-unit", "Run all 6 module unit test suites without E2E binaries");

    const UnitTarget = struct {
        step_name: ?[]const u8,
        desc: []const u8,
        module: *std.Build.Module,
    };
    const unit_targets = [_]UnitTarget{
        .{ .step_name = "test-core", .desc = "Run core module unit tests", .module = core_mod },
        .{ .step_name = "test-store", .desc = "Run store module unit tests", .module = store_mod },
        .{ .step_name = "test-cow", .desc = "Run cow module unit tests", .module = cow_mod },
        .{ .step_name = "test-git", .desc = "Run git module unit tests", .module = git_mod },
        .{ .step_name = "test-cli", .desc = "Run cli module unit tests", .module = cli_mod },
        .{ .step_name = null, .desc = "Run main module unit tests", .module = exe.root_module },
    };
    for (unit_targets) |ut| {
        const unit_tests = b.addTest(.{
            .root_module = ut.module,
        });
        const run_unit_tests = b.addRunArtifact(unit_tests);
        configureTestRunEnv(b, run_unit_tests, clean_test_path);
        test_unit_step.dependOn(&run_unit_tests.step);
        test_step.dependOn(&run_unit_tests.step);
        if (ut.step_name) |sname| {
            const single_step = b.step(sname, ut.desc);
            single_step.dependOn(&run_unit_tests.step);
        }
    }

    const e2e_imports = [_]std.Build.Module.Import{
        .{ .name = "core", .module = core_mod },
        .{ .name = "store", .module = store_mod },
        .{ .name = "cow", .module = cow_mod },
        .{ .name = "git", .module = git_mod },
        .{ .name = "cli", .module = cli_mod },
    };
    const E2eShard = struct {
        step_name: []const u8,
        desc: []const u8,
        path: []const u8,
    };
    const e2e_shards = [_]E2eShard{
        .{ .step_name = "test-e2e-core", .desc = "Run core E2E shard (suite_core.zig)", .path = "src/cli/e2e/suite_core.zig" },
        .{ .step_name = "test-e2e-safety", .desc = "Run safety E2E shard (suite_safety.zig)", .path = "src/cli/e2e/suite_safety.zig" },
        .{ .step_name = "test-e2e-runtime", .desc = "Run runtime E2E shard (suite_runtime.zig)", .path = "src/cli/e2e/suite_runtime.zig" },
        .{ .step_name = "test-e2e-synthesis", .desc = "Run synthesis E2E shard (suite_synthesis.zig)", .path = "src/cli/e2e/suite_synthesis.zig" },
    };
    for (e2e_shards) |shard| {
        const suite_mod = b.createModule(.{
            .root_source_file = b.path(shard.path),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &e2e_imports,
        });
        const suite_tests = b.addTest(.{ .root_module = suite_mod });
        const run_suite_tests = b.addRunArtifact(suite_tests);
        configureTestRunEnv(b, run_suite_tests, clean_test_path);
        run_suite_tests.step.dependOn(b.getInstallStep());
        run_suite_tests.setEnvironmentVariable("METAFS_TEST_BIN", b.getInstallPath(.bin, "metafs"));
        test_step.dependOn(&run_suite_tests.step);
        const shard_step = b.step(shard.step_name, shard.desc);
        shard_step.dependOn(&run_suite_tests.step);
    }

    const test_toolchains_step = b.step("test-toolchains", "Run external compiler E2E tests (zig build, cargo build)");
    const tc_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/e2e/toolchain_heavy_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &e2e_imports,
    });
    const tc_tests = b.addTest(.{ .root_module = tc_mod });
    const run_tc_tests = b.addRunArtifact(tc_tests);
    configureTestRunEnv(b, run_tc_tests, clean_test_path);
    run_tc_tests.step.dependOn(b.getInstallStep());
    run_tc_tests.setEnvironmentVariable("METAFS_TEST_BIN", b.getInstallPath(.bin, "metafs"));
    test_toolchains_step.dependOn(&run_tc_tests.step);

    const test_ledger_trace_step = b.step("test-ledger-trace", "Run two-repo MetaFSResourceLedger ground-truth trace test");
    const lt_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/e2e/suite_synthesis.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &e2e_imports,
    });
    const lt_tests = b.addTest(.{
        .root_module = lt_mod,
        .filters = &.{"E2E Synthesis 4"},
    });
    const run_lt_tests = b.addRunArtifact(lt_tests);
    configureTestRunEnv(b, run_lt_tests, clean_test_path);
    run_lt_tests.step.dependOn(b.getInstallStep());
    run_lt_tests.setEnvironmentVariable("METAFS_TEST_BIN", b.getInstallPath(.bin, "metafs"));
    test_ledger_trace_step.dependOn(&run_lt_tests.step);
}
