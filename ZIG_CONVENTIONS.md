# Zig 0.16.0 Conventions for MetaFS

> **Verified against:** `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/` (`zig version` -> `0.16.0`).  
> **Scope:** Copy-paste-ready idioms for all M1/M2/M3 MetaFS modules. Do **not** use Zig 0.13/0.14/0.15 APIs.  
> **Build validation:** Core snippets below were compile-checked in Zig 0.16.0 for native macOS and `-Dtarget=x86_64-linux-musl`.

---

## 1. Entrypoint & CLI I/O

In Zig 0.16.0, `main` receives `std.process.Init` (`std/process.zig:30`). Standard I/O goes through `std.Io.File.Writer` (`std/Io/File/Writer.zig`) and `init.io` — always flush before exit.

```zig
const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    // Process-lifetime arena (cleaned automatically on exit; threadsafe).
    const arena: std.mem.Allocator = init.arena.allocator();
    // General-purpose allocator (leak-checked in Debug when supported; threadsafe).
    const gpa: std.mem.Allocator = init.gpa;
    // Default Io implementation.
    const io: Io = init.io;
    // Pre-parsed environment map (allocated with gpa; NOT threadsafe).
    _ = init.environ_map;
    _ = gpa;

    // Cross-platform argv slice (allocated in arena).
    const args: []const [:0]const u8 = try init.minimal.args.toSlice(arena);

    // Use initStreaming for stdout/stderr pipes/TTYs to skip a failed pwrite probe
    // (init() also works and auto-falls back on error.Unseekable).
    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buf);
    const stdout: *Io.Writer = &stdout_fw.interface;

    var stderr_buf: [1024]u8 = undefined;
    var stderr_fw: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buf);
    const stderr: *Io.Writer = &stderr_fw.interface;

    try stdout.print("argc={d}\n", .{args.len});
    // Prefer stdout_fw.flush() over stdout.flush() when you want the underlying File.Writer.Error.
    try stdout_fw.flush();

    try stderr.writeAll("diagnostic\n");
    try stderr_fw.flush();

    // Non-zero exit (flushes nothing; always flush stdout/stderr first):
    // std.process.exit(2);
    // Clean exit helper:
    // std.process.cleanExit(io);
}
```

Key verified signatures:
- `std.process.Init` fields: `minimal: Minimal` (`environ: Environ`, `args: Args`), `arena: *std.heap.ArenaAllocator`, `gpa: Allocator`, `io: Io`, `environ_map: *Environ.Map`, `preopens: Preopens` (`std/process.zig:30-56`).
- `Args.toSlice(a: Args, arena: Allocator) ToSliceError![]const [:0]const u8` (`std/process/Args.zig:479`).
- `Io.File.stdout()` / `.stderr()` / `.stdin()` (`std/Io/File.zig:91-129`).
- `Io.File.Writer.init(file: File, io: Io, buffer: []u8)` / `.initStreaming(...)` / `.initDetect(...)` (`std/Io/File/Writer.zig:37-65`).
- `File.Writer.flush(w: *Writer) Error!void` unwraps `w.err.?` on `error.WriteFailed` (`std/Io/File/Writer.zig:255`).
- Unbuffered debug print to stderr (errors ignored): `std.debug.print(...)`.

---

## 2. `std.Build` (0.16.0), `build.zig.zon`, and C Interop

### `build.zig.zon`

```zig
.{
    .name = .metafs,
    .version = "0.1.0",
    .fingerprint = 0x0000000000000000, // Replace with exact value suggested by `zig build`
    .minimum_zig_version = "0.16.0",
    .paths = .{
        "build.zig",
        "build.zig.zon",
        "src",
        "vendor/sqlite3",
    },
}
```

### `build.zig`

In 0.16.0, `addCSourceFile`, `addIncludePath`, `linkSystemLibrary`, and `link_libc` live on **`std.Build.Module`**, **not** on `Step.Compile`.

```zig
const std = @import("std");
const builtin = @import("builtin");

comptime {
    const req = std.SemanticVersion{ .major = 0, .minor = 16, .patch = 0 };
    if (builtin.zig_version.major != req.major or
        builtin.zig_version.minor != req.minor or
        builtin.zig_version.patch != req.patch)
    {
        @compileError(std.fmt.comptimePrint(
            "MetaFS requires Zig {d}.{d}.{d}, found {f}",
            .{ req.major, req.minor, req.patch, builtin.zig_version },
        ));
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Public or internal module (use createModule for private modules).
    const core = b.addModule("core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // C header translation: preferred over inline @cImport.
    const sqlite_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/sqlite3/sqlite3.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sqlite_c.addIncludePath(b.path("vendor/sqlite3"));
    // Optional macro overrides:
    // sqlite_c.defineCMacro("SQLITE_OMIT_LOAD_EXTENSION", "1");

    const store = b.addModule("store", .{
        .root_source_file = b.path("src/store/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // Module-level libc linkage (replaces exe.linkLibC()).
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "sqlite_c", .module = sqlite_c.createModule() },
        },
    });
    store.addIncludePath(b.path("vendor/sqlite3"));
    store.addCSourceFile(.{
        .file = b.path("vendor/sqlite3/sqlite3.c"),
        .flags = &.{
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_OMIT_LOAD_EXTENSION=1",
            // sqlite3.c checks `#ifdef SQLITE_ENABLE_FTS5`, so `=0` would enable FTS5.
            "-USQLITE_ENABLE_FTS5",
        },
    });

    const exe = b.addExecutable(.{
        .name = "metafs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "core", .module = core },
                .{ .name = "store", .module = store },
            },
        }),
    });
    b.installArtifact(exe);

    const test_step = b.step("test", "Run unit tests");
    inline for (.{ core, store, exe.root_module }) |m| {
        const t = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
```

### `@cImport` vs `b.addTranslateC`

- **Both work** in Zig 0.16.0, including cross-compilation with `-Dtarget=x86_64-linux-musl` (verified in `/tmp` with `zig build` and `zig build-exe`).
- **MetaFS convention: use `b.addTranslateC`** (`std/Build.zig:1115`, `std/Build/Step/TranslateC.zig`). It integrates into the build graph as a cached module (`translate_c.createModule()` / `.addModule(name)`), supports `defineCMacro` / `addIncludePath`, and avoids scattering inline `@cImport` blocks across Zig source files.
- Future C-ABI library export (`src/capi/`): use `b.addLibrary(.{ .linkage = .static, ... })` (`std/Build.zig:842`); `addStaticLibrary` / `addSharedLibrary` are gone.

---

## 3. Collections & Memory Hygiene

`std.ArrayList(T)` is now **unmanaged by default** (`std/std.zig:49`). `ArrayListUnmanaged` is a deprecated alias to `ArrayList`. `std.array_list.Managed` is deprecated (`std/array_list.zig:10`).

```zig
const std = @import("std");

// 1. ArrayList (unmanaged by default): .empty + explicit allocator
var list: std.ArrayList([]const u8) = .empty;
defer list.deinit(gpa);
try list.append(gpa, "item");
try list.appendSlice(gpa, &.{ "a", "b" });
const owned = try list.toOwnedSlice(gpa);
defer gpa.free(owned);

// 2. StringHashMapUnmanaged: .empty + explicit allocator
// Caller owns key/value memory.
var map: std.StringHashMapUnmanaged(u32) = .empty;
defer map.deinit(gpa);
try map.put(gpa, "key", 42);
if (map.get("key")) |val| _ = val;
_ = map.fetchRemove("key");

// 3. Per-command ArenaAllocator (when not using init.arena directly)
var arena_state = std.heap.ArenaAllocator.init(gpa);
defer arena_state.deinit();
const arena = arena_state.allocator();

// 4. Leak-checking allocator outside tests (replaces GeneralPurposeAllocator)
var debug_alloc: std.heap.DebugAllocator(.{}) = .init;
defer _ = debug_alloc.deinit();
const da = debug_alloc.allocator();
```

Testing & hygiene rules:
- Use `std.testing.allocator` in all unit tests; any leak fails `zig build test` (`std/testing.zig:21`).
- Use `std.testing.io` when a test needs an `Io` instance (`std/testing.zig:35`).
- Use `var tmp = std.testing.tmpDir(.{}); defer tmp.cleanup();` for scratch directories (`std/testing.zig:618-634`).
- Pair every resource acquisition (`openDir`, `openFile`, `createFile`, `sqlite3_open_v2`, `Environ.Map.clone`, `toOwnedSlice`, `process.run`) with immediate `defer` / `errdefer`.
- **Pitfall (`SelectiveWalker`):** `SelectiveWalker.deinit()` frees `name_buffer` and `stack` only — it does **not** close open child `Dir` handles if you exit early on error (`std/Io/Dir.zig:298-314`). Drain with `while (walker.stack.items.len > 1) walker.leave(io);` in `defer` or error cleanup.

---

## 4. Filesystem, `std.Io`, & OS Syscalls

`std.fs` is mostly deprecated stubs redirecting to `std.Io.Dir` (`std/fs.zig`). Always use `std.Io.Dir`, `std.Io.File`, and `std.Io.Dir.path`.

### Parameter-Order Trap

Most `Io.Dir` methods take **`io` as the 2nd parameter**, **except `rename` / `renamePreserve` / `renameAbsolute` / `hardLink`** which take **`io` after the paths** (`std/Io/Dir.zig`):

```zig
const Dir = std.Io.Dir;
const File = std.Io.File;

// Path helpers (replaces std.fs.path)
const joined = try Dir.path.join(gpa, &.{ root, "nodes", node_id });
defer gpa.free(joined);

// cwd() is NOT iterable; openDir with .iterate = true to iterate.
var dir = try Dir.cwd().openDir(io, path, .{
    .iterate = true,
    .follow_symlinks = false,
});
defer dir.close(io);

// Directories & files (io is 2nd arg)
try dir.createDirPath(io, "a/b");
try dir.writeFile(io, .{ .sub_path = "a/b/file.txt", .data = "hello" });

const content = try dir.readFileAlloc(io, "a/b/file.txt", gpa, .limited(1024 * 1024));
defer gpa.free(content);

const st: File.Stat = try dir.statFile(io, "a/b/file.txt", .{}); // st.mtime is Io.Timestamp
var rp_buf: [Dir.max_path_bytes]u8 = undefined;
const rp_len = try dir.realPathFile(io, "a/b/file.txt", &rp_buf);
_ = rp_buf[0..rp_len];

const canon = try Dir.realPathFileAlloc(dir, io, "a/b/file.txt", gpa);
defer gpa.free(canon);

try dir.symLink(io, "target", "link", .{});
var link_buf: [Dir.max_path_bytes]u8 = undefined;
const link_len = try dir.readLink(io, "link", &link_buf);
_ = link_buf[0..link_len];

try dir.deleteFile(io, "link");
try dir.deleteTree(io, "a");

// rename (io is LAST!)
try Dir.rename(dir, "old", dir, "new", io);
try Dir.renameAbsolute("/abs/old", "/abs/new", io);
```

### Timestamps (`mtime = now()`) & Current Time

```zig
// Refresh access + modification time to wall clock (rollback invariant).
const f = try dir.openFile(io, sub_path, .{ .mode = .read_write, .follow_symlinks = false });
defer f.close(io);
try f.setTimestampsNow(io);

// Or update mtime only:
try f.setTimestamps(io, .{
    .access_timestamp = .unchanged,
    .modify_timestamp = .now,
});

// Current timestamps (replaces std.time.milliTimestamp / nanoTimestamp)
const now_real: std.Io.Timestamp = std.Io.Clock.real.now(io);
const now_ms: i64 = now_real.toMilliseconds();
const now_ns: i96 = now_real.toNanoseconds();
_ = now_ms;
_ = now_ns;
```

### File Locking (`flock`)

```zig
// High-level cross-platform advisory lock (std/Io/File.zig:148,640-655).
const lock_file = try dir.createFile(io, "build_slots.lock", .{
    .truncate = false,
    .lock = .exclusive, // or .none then call lock()/tryLock()
    .lock_nonblocking = false,
});
defer lock_file.close(io);

// Or explicit acquire/release on an open File:
try lock_file.lock(io, .exclusive); // .shared | .exclusive | .none
defer lock_file.unlock(io);
// Non-blocking: const acquired = try lock_file.tryLock(io, .exclusive);

// Low-level POSIX/libc fallback when holding a raw fd (std.posix.flock is removed):
// const rc = std.c.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
// const err = std.c.errno(rc); // .SUCCESS, .AGAIN, ...
// On Linux without libc: std.os.linux.errno(std.os.linux.flock(fd, std.posix.LOCK.EX));
```

### macOS `clonefile(2)` & Linux `FICLONE`

Neither `clonefile` nor `FICLONE` exists in Zig 0.16.0 `std`. Declare them directly per `DESIGN.md §4.1`:

```zig
const builtin = @import("builtin");
const std = @import("std");

// macOS APFS clonefile(2) — requires libc (already linked by MetaFS).
pub const macos = if (builtin.os.tag == .macos) struct {
    pub const CLONE_NOFOLLOW: u32 = 0x0001;
    pub extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

    pub fn clone(src: [*:0]const u8, dst: [*:0]const u8) std.c.E {
        return std.c.errno(clonefile(src, dst, CLONE_NOFOLLOW)); // .SUCCESS == 0
    }
} else struct {};

// Linux FICLONE ioctl — direct syscall, works with or without libc.
pub const linux = if (builtin.os.tag == .linux) struct {
    // 0x40049409 on x86_64/aarch64; IOW computes arch-specific bits (e.g. mips/ppc).
    pub const FICLONE: u32 = std.os.linux.IOCTL.IOW(0x94, 9, c_int);

    pub fn ficlone(dst_fd: std.os.linux.fd_t, src_fd: std.os.linux.fd_t) std.os.linux.E {
        const rc = std.os.linux.ioctl(dst_fd, FICLONE, @intCast(src_fd));
        return std.os.linux.errno(rc); // .SUCCESS, .OPNOTSUPP, .XDEV, ...
    }
} else struct {};
```

Verified: `std.os.linux.ioctl(fd: fd_t, request: u32, arg: usize) usize` (`std/os/linux.zig:2759`), `std.os.linux.errno(r: usize) E` (`std/os/linux.zig:592`), `std.c.errno(rc: anytype) E` (`std/c.zig:76`), `std.os.linux.IOCTL.IOW` (`std/os/linux/ioctl.zig:45`).

---

## 5. Subprocesses & Custom Environment (`git` Plumbing / `metafs exec`)

`std.process.Child.run` is replaced by `std.process.run` (`std/process.zig:496`). `std.process.EnvMap` is replaced by `std.process.Environ.Map` (`std/process/Environ.zig:99`).

```zig
const std = @import("std");

// 1. Capture stdout + stderr + exit status (e.g., git plumbing).
var env = try init.environ_map.clone(gpa);
defer env.deinit();
try env.put("GIT_DIR", host_git_dir);
try env.put("GIT_WORK_TREE", work_dir);
try env.put("GIT_INDEX_FILE", index_path);

const result = try std.process.run(gpa, io, .{
    .argv = &.{
        "git",
        "-c", "core.checkStat=minimal",
        "-c", "core.fileMode=true",
        "-c", "core.quotepath=false",
        "write-tree",
    },
    .cwd = .{ .path = work_dir }, // .inherit | .{ .dir = d } | .{ .path = p }
    .environ_map = &env,
    .stdout_limit = .limited(16 * 1024 * 1024),
    .stderr_limit = .limited(1 * 1024 * 1024),
});
defer gpa.free(result.stdout);
defer gpa.free(result.stderr);

switch (result.term) {
    .exited => |code| { _ = code; },
    .signal => |sig| { _ = sig; },
    .stopped => |sig| { _ = sig; },
    .unknown => |raw| { _ = raw; },
}

// 2. Streaming / long-lived child (e.g., `metafs exec` with inherited stdio).
var child = try std.process.spawn(io, .{
    .argv = cmd_argv,
    .cwd = .{ .path = work_dir },
    .environ_map = &env,
    .stdin = .inherit,
    .stdout = .inherit,
    .stderr = .inherit,
});
defer child.kill(io); // Safe/idempotent after wait() (std/process/Child.zig:116).
const term = try child.wait(io);
_ = term;
```

- **Pitfall:** `options.environ_map`'s `PATH` is **not** used to resolve `argv[0]`; resolution always uses the parent process environment (`std/process.zig:365-367`).
- `std.process.run` drains both pipes via `Io.File.MultiReader` and callers own `result.stdout` and `result.stderr`.

---

## 6. JSON & Concurrency

### JSON Parsing & Serialization (`std/json.zig`, `std/json/static.zig`, `std/json/Stringify.zig`)

```zig
const std = @import("std");

const MetafsConfig = struct {
    version: u32 = 1,
    adapters: struct {
        enabled: []const []const u8 = &.{},
        rust: struct {
            warm_target_cow: bool = false,
        } = .{},
    } = .{},
};

// Parse (owning Parsed(T) — must call deinit()).
const parsed = try std.json.parseFromSlice(MetafsConfig, gpa, raw_json, .{
    .ignore_unknown_fields = true,
});
defer parsed.deinit();
// Or with an arena: std.json.parseFromSliceLeaky(MetafsConfig, arena, raw_json, .{ ... });

// Serialize Option A: inline format with {f} (Zig 0.16.0 format specifier!).
try stdout.print("{f}\n", .{std.json.fmt(.{
    .ok = true,
    .schema_version = 1,
    .command = "version",
}, .{})});

// Serialize Option B: direct to *std.Io.Writer.
try std.json.Stringify.value(payload, .{ .whitespace = .minified }, stdout);

// Serialize Option C: owned heap slice.
const json_bytes = try std.json.Stringify.valueAlloc(gpa, payload, .{});
defer gpa.free(json_bytes);

// Serialize Option D: streaming writer.
var jw: std.json.Stringify = .{ .writer = stdout, .options = .{} };
try jw.beginObject();
try jw.objectField("ok");
try jw.write(true);
try jw.endObject();
```

Custom `format` methods on Zig types take **`(self: T, writer: *std.Io.Writer) std.Io.Writer.Error!void`** and are invoked with **`{f}`** (not `{}`) (`std/json.zig:125`, `std/SemanticVersion.zig:153`).

### Concurrency (`std.Io` replaces `std.Thread.Mutex` / `std.Thread.Pool`)

`std.Thread` no longer contains `Mutex`, `Condition`, `RwLock`, `Semaphore`, or `Pool`. All synchronization and structured concurrency live in `std.Io` (`std/Io.zig`):

```zig
const std = @import("std");

// Mutex (std/Io.zig:1587)
var mutex: std.Io.Mutex = .init;
try mutex.lock(io); // or mutex.lockUncancelable(io)
defer mutex.unlock(io);

// RwLock (std/Io/RwLock.zig) & Semaphore (std/Io/Semaphore.zig)
var rw: std.Io.RwLock = .init;
try rw.lockShared(io);
defer rw.unlockShared(io);

// Structured task fan-out (replaces std.Thread.Pool; std/Io.zig:1218)
// Worker return type must be coercible to std.Io.Cancelable!void.
const Work = struct {
    fn run(out: *u64) std.Io.Cancelable!void {
        out.* = 1;
    }
};
var group: std.Io.Group = .init;
defer group.cancel(io); // Idempotent cleanup if awaiting fails or returns early.
var out: u64 = 0;
group.async(io, Work.run, .{&out}); // or try group.concurrent(io, ...)
try group.await(io);

// Raw OS thread & CPU count still live in std.Thread:
const cpus: usize = try std.Thread.getCpuCount();
_ = cpus;
```

---

## 7. Banned 0.13–0.15 Idioms (Cheat Sheet)

| Banned / Removed / Deprecated Idiom | Zig 0.16.0 Replacement | Verified Stdlib Source |
| --- | --- | --- |
| `pub fn main() !void` | `pub fn main(init: std.process.Init) !void` | `std/process.zig:30`, `init/src/main.zig:6` |
| `std.io.getStdOut()` / `getStdErr()` / `getStdIn()` | `std.Io.File.Writer.initStreaming(.stdout(), io, &buf)` / `.stderr()` | `std/Io/File.zig:91-129`, `std/Io/File/Writer.zig:48` |
| `std.process.argsAlloc()` / `argsWithAllocator()` | `init.minimal.args.toSlice(arena)` or `.iterate()` | `std/process/Args.zig:456,479` |
| `std.process.getEnvMap(gpa)` | `init.environ_map` (clone via `init.environ_map.clone(gpa)`) | `std/process.zig:44`, `std/process/Environ.zig:342` |
| `std.process.Child.run(.{ ... })` | `std.process.run(gpa, io, .{ ... })` | `std/process.zig:496` |
| `std.process.EnvMap` | `std.process.Environ.Map` | `std/process/Environ.zig:99` |
| `exe.linkLibC()` / `exe.addCSourceFile(...)` / `exe.addIncludePath(...)` | Call on `*std.Build.Module` (`mod.addCSourceFile(...)`, `.link_libc = true`) | `std/Build/Module.zig:234,431,485` |
| `b.addStaticLibrary(...)` / `b.addSharedLibrary(...)` | `b.addLibrary(.{ .linkage = .static/.dynamic, ... })` | `std/Build.zig:842` |
| `std.ArrayList(T).init(alloc)` / `std.array_list.Managed` | `var list: std.ArrayList(T) = .empty;` + pass `alloc` to each method | `std/std.zig:49`, `std/array_list.zig:10,591` |
| `std.ArrayListUnmanaged(T)` | `std.ArrayList(T)` (alias is deprecated) | `std/std.zig:59` |
| `std.heap.GeneralPurposeAllocator(.{})` | `std.heap.DebugAllocator(.{})` (`.init`) | `std/heap.zig:20` |
| `std.fs.cwd()` / `std.fs.openDirAbsolute()` / `std.fs.File` | `std.Io.Dir.cwd()` / `std.Io.Dir.openDirAbsolute()` / `std.Io.File` | `std/fs.zig`, `std/Io/Dir.zig:88,485` |
| `std.fs.path` | `std.Io.Dir.path` | `std/fs.zig:6`, `std/Io/Dir.zig:17` |
| `std.time.milliTimestamp()` / `nanoTimestamp()` | `std.Io.Clock.real.now(io).toMilliseconds()` / `.toNanoseconds()` | `std/time.zig`, `std/Io.zig:778,909` |
| `std.posix.flock` / `std.posix.open` / `std.posix.close` | `Io.File.lock` / `Io.Dir.openFile` / `Io.File.close` (or `std.c.flock` / `std.os.linux.flock`) | `std/Io/File.zig:221,640`, `std/posix.zig` |
| `std.json.stringify(v, opts, writer)` | `std.json.Stringify.value(v, opts, writer)` or `std.json.fmt(v, opts)` with `{f}` | `std/json.zig:102`, `std/json/Stringify.zig:573` |
| `std.Thread.Mutex` / `Condition` / `RwLock` / `Semaphore` | `std.Io.Mutex` / `Condition` / `RwLock` / `Semaphore` | `std/Thread.zig`, `std/Io.zig:48-49,1587,1653` |
| `std.Thread.Pool` | `std.Io.Group` (`.init`, `.async`/`.concurrent`, `.await(io)`) | `std/Thread.zig`, `std/Io.zig:1218` |
| `pub fn format(self, comptime fmt, opts, w)` + `"{}"` | `pub fn format(self, w: *std.Io.Writer) Io.Writer.Error!void` + `"{f}"` | `std/json.zig:125`, `std/SemanticVersion.zig:153` |
| `std.Io.Writer.Allocating` -> forgetting `deinit()` | `var aw: std.Io.Writer.Allocating = .init(gpa); defer aw.deinit();` | `std/Io/Writer.zig:2502` |
| `usingnamespace` | Removed from Zig 0.16.0; re-export explicit `pub const` decls | `std/` (0 occurrences) |
| `inline @cImport` in new library modules | Prefer `b.addTranslateC` module wired via `.imports` | `std/Build.zig:1115`, `std/Build/Step/TranslateC.zig` |
