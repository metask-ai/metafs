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

pub fn build(b: *std.Build) void {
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

    // Strict unidirectional module DAG per DESIGN.md §2.2:
    //   core            -> std only
    //   store/cow/git/adapter -> core (+ vendored sqlite3.c for store)
    //   cli             -> core, store, cow, git, adapter
    //   metafs exe      -> cli, core (links libc transitively via store)
    const core_mod = b.addModule("core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    core_mod.addOptions("build_options", build_options);

    const store_mod = b.addModule("store", .{
        .root_source_file = b.path("src/store/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "core", .module = core_mod },
        },
    });
    // Note: SQLite checks `#ifdef SQLITE_ENABLE_FTS5`, so `-DSQLITE_ENABLE_FTS5=0`
    // would actually *enable* FTS5. Use `-USQLITE_ENABLE_FTS5` to keep it disabled.
    const sqlite_cflags: []const []const u8 = &.{
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_OMIT_LOAD_EXTENSION=1",
        "-USQLITE_ENABLE_FTS5",
        "-DSQLITE_DQS=0",
    };
    store_mod.addIncludePath(b.path("vendor/sqlite3"));
    store_mod.addCSourceFile(.{
        .file = b.path("vendor/sqlite3/sqlite3.c"),
        .flags = sqlite_cflags,
    });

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

    const adapter_mod = b.addModule("adapter", .{
        .root_source_file = b.path("src/adapter/root.zig"),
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
            .{ .name = "adapter", .module = adapter_mod },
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
    const test_modules = [_]*std.Build.Module{
        core_mod,
        store_mod,
        cow_mod,
        git_mod,
        adapter_mod,
        cli_mod,
        exe.root_module,
    };
    for (test_modules) |mod| {
        const unit_tests = b.addTest(.{
            .root_module = mod,
        });
        const run_unit_tests = b.addRunArtifact(unit_tests);
        test_step.dependOn(&run_unit_tests.step);
    }

    const e2e_imports = [_]std.Build.Module.Import{
        .{ .name = "core", .module = core_mod },
        .{ .name = "store", .module = store_mod },
        .{ .name = "cow", .module = cow_mod },
        .{ .name = "git", .module = git_mod },
        .{ .name = "adapter", .module = adapter_mod },
        .{ .name = "cli", .module = cli_mod },
    };
    const e2e_suites = [_][]const u8{
        "src/cli/e2e/suite_core.zig",
        "src/cli/e2e/suite_safety.zig",
        "src/cli/e2e/suite_runtime.zig",
        "src/cli/e2e/suite_synthesis.zig",
    };
    for (e2e_suites) |suite_path| {
        const suite_mod = b.createModule(.{
            .root_source_file = b.path(suite_path),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &e2e_imports,
        });
        const suite_tests = b.addTest(.{ .root_module = suite_mod });
        const run_suite_tests = b.addRunArtifact(suite_tests);
        run_suite_tests.step.dependOn(b.getInstallStep());
        run_suite_tests.setEnvironmentVariable("METAFS_TEST_BIN", b.getInstallPath(.bin, "metafs"));
        test_step.dependOn(&run_suite_tests.step);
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
    run_lt_tests.step.dependOn(b.getInstallStep());
    run_lt_tests.setEnvironmentVariable("METAFS_TEST_BIN", b.getInstallPath(.bin, "metafs"));
    test_ledger_trace_step.dependOn(&run_lt_tests.step);
}
