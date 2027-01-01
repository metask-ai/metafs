# MetaFS Engineering Discipline & Zig 0.16.0 Safety Idioms

Mandatory engineering constitution for anyone modifying `src/`, `build.zig`, or `specs/tla/`.
Read [`ARCHITECTURE.md`](ARCHITECTURE.md) first so every change respects the four orthogonal
dimensions (`Workspace`, `WarmDir`, `Slot & Lease`, `Step`) and explicit non-goals.

---

## Part 1 — Seven Hard Anti-Bloat & Orthogonality Rules

### 1. Diagnose Dimension Boundary Violations — Never Symptom-Patch (`严禁头痛医头脚痛医脚`)
When a budget or timeout trips, diagnose *which dimension boundary was violated* instead of
inflating limits to swallow misplaced state:
- **Cautionary lesson (`seeds_digest` vs. `WarmDir` / `Ephemeral`)**:
  When an unexcluded `node_modules/` or build cache trips `seeds_digest`, **never** raise
  `max_seed_digest_total_bytes` from `16 MiB` to `256 MiB` (turning `<15ms` `metafs status` into a
  multi-second disk scan). Derived caches belong in `warm_dirs` (`Cache`) or `exclude_dirs`
  (`Ephemeral`), never `Seed`. Keep `src/git/seeds.zig` `stat-first` budgets tight (`<= 4 MiB`
  single file, `<= 16 MiB` total, `<= 512` entries, depth `<= 64`, reading **0** regular-file bytes
  on overflow and returning `null` fail-closed).
- **Cautionary lesson (`SLOT_TIMEOUT` vs. `--no-slot`)**:
  Never silence `SLOT_TIMEOUT` (exit `4`) on heavy compilations (`zig build`, `cargo build`) by
  passing `--no-slot` — bypassing `HostEnvelope` RAM/CPU throttling causes multi-agent OOM thrash.
  Honor the Rejection Receipt: queue, serialize with `--lock`, or lower `--jobs`.

### 2. Never Build Half a Bazel or Half a Container
- **No hermetic toolchain/env theater**: Never hash binaries along `PATH`, compiler `--version`
  strings, or caller environment variables (no caller-env HMACs), and never include `warm_dirs` or
  `exclude_dirs` in `FastStateDigest` or `seeds_digest`.
- **No half-baked OS sandboxes**: Never add Landlock, macOS Seatbelt (`sandbox-exec`), `chroot`,
  or seccomp syscalls.
- **No language-specific shims**: Never re-introduce `src/adapter/`, `zig_shim`, `RUSTC_WRAPPER`
  injection, or compiler-flag rewriting.

### 3. Reuse Existing Primitives Before Adding Tables, Files, or Walkers (`> 300` Net LOC Smell)
- **Frozen SQLite schemas**: The **`13` tables in `<repo>/.metafs/state.db` (`PRAGMA user_version = 5`)**
  and **`4` tables in `~/.metafs/resources.db` (`PRAGMA user_version = 1`)** are frozen. Express new
  causal, verification, or telemetry views as projections over `steps` rather than new tables.
- **Reuse canonical internal primitives**:
  - Path normalization, glob matching, reserved roots (`.git`, `.metafs`): `core.policy_match`
  - `O_NOFOLLOW` FD-anchored traversal, stat, mtime, deletion: `git.worktree_fd` & `cow.posix_fs`
  - Zero-allocation CLI option parsing: `args.FlagCursor` (`src/cli/args.zig`)
- **300-LOC redline**: Treat any core feature or fix exceeding **`> 300` net LOC** as an immediate
  design smell — stop, audit for dimension leaks or non-goal creep, and simplify first.

### 4. Black-Box Algebraic & Direct-Execution Oracles Over White-Box Mocks
- **Zero white-box reaches or fake SQL rows**: E2E suites in `src/cli/e2e/` must exercise the real
  CLI inside dirty-world workspaces (ignored seeds, untracked files, spaces/Unicode paths, reused
  repos) and validate through `oracle.zig` (`assertGlobalInvariants()` + `assertCausalTrajectory()`)
  and `verification_oracle_test.zig` (Direct-Execution Oracle). Never `@import` private state to
  assert internal structs, and **never** `INSERT` hand-crafted `op_journal` / `workspaces` rows to
  fake crashes (which hides real serialization and ordering bugs).
- **Real failpoints & author separation**: Inject crashes exclusively via `cmd_ctx.TestFailpoint`
  at real non-atomic write boundaries and recover via `metafs sys doctor --repair`. On non-trivial
  invariants, separate test/oracle authors from core authors so blind spots are challenged.

### 5. Zero Pipe Pollution & Zero Read-Only Sidecars
- **100% `metafs exec` pipe purity**: `metafs exec` must write **0 extra bytes** to child `stdout`
  or `stderr` so piped JSON, tarballs, and compiler streams stay byte-exact.
- **0-byte read-only & `--dry-run` purity**: Read-only queries (`ls`, `show`, `status`, `diff`,
  `refs`, `leases`, `ops`, `env`, `log`) and `--dry-run` must write **0 bytes** to disk, create
  **0 lockfiles** (`NodeLock.tryAcquireExisting`), and create **0 `-wal`/`-shm` sidecars**
  (`metafs-ro-wal` VFS).

### 6. Keep `CLI v2` Hard-Cut Clean
Never add `v1` aliases (`list`, `checkpoint`, `rollback`, `commit`, `tree`, top-level
`init`/`doctor`/`gc`/`warm`/`pool`, `--force`, `fork --at`, `diff --against`), `DEPRECATED` shims,
or legacy `"adapters"` config fallbacks. Removed forms fail closed with exit `2`
(`CLI_V1_REMOVED`, `FORCE_FLAG_REMOVED`, `CONFIG_V1_ADAPTERS_REMOVED`) and an exact `v2` hint while
keeping [`../JSON_SCHEMA_V2.md`](../JSON_SCHEMA_V2.md) frozen at `schema_version: 2`.

### 7. Protect the Fast Inner Loop
- **Single-link E2E (`<30s`)**: Keep all core E2E shards linked once in `src/cli/e2e/suite_all.zig`
  (6 parallel `METAFS_E2E_FILTER` runs); isolate slow external compilers in `zig build test-toolchains`.
- **Sub-15s TLA+ (`<15s`)**: Keep `./scripts/check_tla.sh` under `15s` via orthogonal 3-spec
  decomposition and small-scope constants (`-coverage 1`, zero bug-hiding `STATE_CONSTRAINT`s).
- **Sub-15ms `status` (`<15ms`)**: Keep `DIRC`+`TREE` fast paths and `openRepoContextOrErr` at
  **0** `git` subprocess spawns, and `seeds_digest` at **0** regular-file bytes read on overflow.
- **Debug inner loop, `ReleaseSafe` outer gate**: Use default `Debug` `zig build test-unit` /
  `test-e2e` during edit iterations; reserve LLVM `ReleaseSafe` and Linux `musl` cross-builds for
  pre-merge/release verification.

---

## Part 2 — Mandatory Zig `0.16.0` & Filesystem Safety Idioms

MetaFS pins exact **Zig `0.16.0`** (`.zigversion` + comptime guard in `build.zig`).

| Banned Zig 0.13–0.15 Idiom | Mandatory Zig `0.16.0` Idiom |
| --- | --- |
| `pub fn main() !void` / `std.process.argsAlloc` | `pub fn main(init: std.process.Init) !void` + `init.minimal.args.toSlice(arena)` |
| `std.io.getStdOut()` / `getStdErr()` | `Io.File.Writer.initStreaming(.stdout(), io, &buf)` + `try fw.flush()` |
| `std.fs.*` / `std.fs.path` | `std.Io.Dir` / `std.Io.File` / `std.Io.Dir.path` |
| `std.process.Child.run` / `std.process.EnvMap` | `std.process.run(gpa, io, .{...})` / `std.process.Environ.Map` (`init.environ_map`) |
| `std.ArrayList(T).init(gpa)` / `ArrayListUnmanaged` | `var list: std.ArrayList(T) = .empty; defer list.deinit(gpa);` |
| `std.heap.GeneralPurposeAllocator(.{})` | `var da: std.heap.DebugAllocator(.{}) = .init;` |
| `std.time.milliTimestamp()` / `std.posix.flock` | `Io.Clock.real.now(io).toMilliseconds()` / `Io.File.lock(io, .exclusive)` |
| `std.Thread.Mutex` / `std.Thread.Pool` | `std.Io.Mutex` (`.init`) / `std.Io.Group` (`.init`, `defer group.cancel(io)`) |
| `exe.linkLibC()` / `exe.addCSourceFile(...)` | Set `.link_libc = true` and `mod.addCSourceFile(...)` on `*std.Build.Module` |
| Custom `format(..., fmt, opts, w)` + `"{}"` | `pub fn format(self: T, w: *Io.Writer) Io.Writer.Error!void` + `"{f}"` |

### 1. Entrypoint, `Io.File.Writer.flush()`, Subprocesses & `{f}` JSON

```zig
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var env = try init.environ_map.clone(gpa);
    defer env.deinit();
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "--version" },
        .environ_map = &env, // Pitfall: environ_map PATH does NOT resolve argv[0]!
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    var out_buf: [4096]u8 = undefined;
    var out_fw: Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const stdout: *Io.Writer = &out_fw.interface;
    try stdout.print("{f}\n", .{std.json.fmt(.{ .ok = true, .argc = args.len }, .{})});
    try out_fw.flush(); // Always flush before return or std.process.exit()!
}
```

### 2. `std.Build.Module` C Interop & Static SQLite (`build.zig`)

```zig
const sqlite_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
sqlite_mod.addIncludePath(cRelPath(b, cwd_is_root, "vendor/sqlite3"));
sqlite_mod.addCSourceFile(.{
    .file = cRelPath(b, cwd_is_root, "vendor/sqlite3/sqlite3.c"), // cwd_relative reuses sqlite3.o across CoW workspaces
    .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_OMIT_LOAD_EXTENSION=1", "-USQLITE_ENABLE_FTS5", "-DSQLITE_DQS=0" },
});
const sqlite_lib = b.addLibrary(.{ .linkage = .static, .name = "sqlite3", .root_module = sqlite_mod });
store_mod.linkLibrary(sqlite_lib); // sqlite3.c checks #ifdef SQLITE_ENABLE_FTS5: use -U, never =0!
```

### 3. Zero-Leak `std.testing.allocator`, `defer` / `errdefer` & `Io.Dir` Parameter Order

- Run all tests with `std.testing.allocator` and `std.testing.io` (**0 leaks tolerated**); pair
  every resource acquisition (`openDir`, `openFile`, `Stmt.prepare`, `toOwnedSlice`, element loops)
  with immediate `defer` / `errdefer`.
- **`Io.Dir` argument-order trap**: Most `Io.Dir` calls take **`io` 2nd**
  (`try dir.statFile(io, sub, .{ .follow_symlinks = false })`), **except** `Dir.rename`,
  `Dir.renameAbsolute`, and `Dir.hardLink`, which take **`io` last**
  (`try Dir.rename(dir, "tmp", dir, "final", io)`).

### 4. FD-Anchored `O_NOFOLLOW` Traversal — NEVER `Dir.walk()` on Mutable Trees

Never call `std.Io.Dir.walk()` on workspace, staging, or cache trees (it lacks TOCTOU symlink
containment, and `SelectiveWalker.deinit()` leaks open child FDs on early error exit). Traverse
component-by-component with `.follow_symlinks = false` / `O_NOFOLLOW` (`src/git/worktree_fd.zig`,
`src/cow/posix_fs.zig`):

```zig
var root = try Io.Dir.cwd().openDir(io, work_tree, .{ .iterate = true, .follow_symlinks = false });
defer root.close(io);
var ph = try worktree_fd.openParentDirNoFollow(io, root, rel_path); // blocks "..", leading "/", intermediate symlinks
defer ph.deinit(io);
const st = try ph.dir.statFile(io, ph.leaf, .{ .follow_symlinks = false });
```

### 5. Kernel CoW (`clonefileat` / `FICLONE`) — `EXDEV` vs. `EOPNOTSUPP`

Declare syscalls directly (`src/cow/macos.zig`, `src/cow/linux.zig`) and separate cross-device
errors from unsupported filesystems:

```zig
// macOS APFS: extern "c" fn clonefileat(sfd: c_int, s: [*:0]const u8, dfd: c_int, d: [*:0]const u8, flags: u32) c_int;
//             pass CLONE_NOFOLLOW (0x0001) and inspect std.c.errno(rc).
// Linux CoW:  FICLONE = std.os.linux.IOCTL.IOW(0x94, 9, c_int) (0x40049409 on x86_64/aarch64)
switch (std.os.linux.errno(std.os.linux.ioctl(dst_fd, FICLONE, @intCast(src_fd)))) {
    .SUCCESS => {}, // copy permissions + timestamps onto dst_fd
    .XDEV => return CowError.CrossDeviceExdev, // FAIL CLOSED (EXDEV_CROSS_FS, exit 5) unless --allow-cross-fs-copy!
    .OPNOTSUPP, .INVAL => try posix.copyFileFallbackFromFds(src_fd, dst_fd, src_meta), // explicit copy_fallback
    else => |e| return posix.linuxErrnoToCowError(e),
}
```
