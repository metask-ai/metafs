---
name: metafs-workspace
description: CoW workspace manager on Git — Isolation (parallel workspaces, clean branch export), Resource (slots/ports, pooled build leases, --lock), and Cache (warm_dirs). Use instead of git worktree for parallel directories, parallel agents/subagents, or isolated builds/ports — and whenever METAFS_NODE_ID is set.
---

# MetaFS

Requires `git` and a repo with >=1 commit (skip for single-agent edits). State lives in `<repo>/.metafs/`; host working tree, index, and `HEAD` stay untouched.

## Three Primitives

- **Isolation**: CoW dir at `<repo>/.metafs/nodes/<id>/work` (no `.git`). `snap` saves **tracked and non-ignored untracked files** (seeds survive `restore`); `pin` protects from `git gc`. `export` writes one commit to a host branch (detached HEAD ok; snapshots default `--onto head`, pass `--onto base` for delta). `rm` keeps pins.
- **Resource**: `slots` -> `METAFS_SLOT_*`; `bindings` -> `$METAFS_BINDINGS_FILE` (`shared` untouched on `rm`; allocations freed on `rm`). Pooled `exec` sets `METAFS_BUILD_JOBS`/`CARGO_BUILD_JOBS`/`CMAKE_BUILD_PARALLEL_LEVEL`/`MAKEFLAGS`; `--lock <name>[:count]` (config `resources`) sets `METAFS_LOCKS`.
- **Cache**: prefer gitignored `.metafs/config.json` over tracked `.metafs.json` (objects merge, arrays `exclude_dirs`/`warm_dirs` **replace** `.metafs.json`). Put disposable outputs (`dist`, `zig-out`, `.pytest_cache`) in `exclude_dirs`; put CoW-reusable build caches in `warm_dirs` — e.g. Cargo `{"path": "target", "exclude": ["debug/incremental", "tmp"]}` or Zig `{"path": ".zig-cache", "exclude": ["tmp"]}` (reuses `.zig-cache/o` C/object subtrees across paths while root Zig steps re-link). `exclude` is **relative to `path`**; `warm_dirs` are auto-excluded (do not duplicate in `exclude_dirs`). Even if host has the dir, `create --from host` starts cold (`miss`) until warmed via `sys warm`, `--copy-build-cache`, or clean pooled `exec` (`exit 0`). `warm_cache[].status == "hit"` means CoW seeded, **not** 100% compiler reuse.

## Commands

Pass `--json` (except live `exec`, which streams child output; `sys warm --json` redirects child stdout to stderr) and `--dry-run` to preview. Run `metafs help <cmd>` or `metafs help config` for flags, full config schema, and examples.

- **Isolation**: `sys init`, `create`, `fork`, `snap`, `restore`, `export`, `rm`, `pin`, `unpin`
- **Resource**: `exec`, `try`, `leases`, `sys lease revoke`, `sys resources ls|release`
- **Cache**: `sys warm`, `sys gc [--purge-warm-cache]`
- **Observe**: `ls`, `status`, `show`, `diff`, `refs`, `ops`, `env`, `sys doctor --repair`

## Examples

```sh
metafs sys init --json
printf '{"version":2,"exclude_dirs":["dist"],"warm_dirs":[{"path":"target","exclude":["debug/incremental","tmp"]}],"resources":{"db":1}}\n' > .metafs/config.json
metafs sys warm --from host --json -- cargo test --no-run
metafs create fix-a --from host --json && metafs create fix-b --from host --json
metafs exec fix-a --git-shim=readonly --lock db -- cargo test
metafs snap fix-a -m "fix-a passing" --json
metafs diff fix-a@base..fix-a --stat
metafs export fix-a --branch metafs/fix-a -m "fix: approach A" --json
git cherry-pick metafs/fix-a && metafs rm fix-a --json && metafs rm fix-b --discard-unexported --json && git branch -D metafs/fix-a
```

External CLI (`--no-slot` outer session): `metafs exec fix-a --no-slot --git-shim=readonly -- claude -p "<task>"`
Inside `work/` (`METAFS_NODE_ID` set): `metafs status fix-a --json` then `PORT="$METAFS_SLOT_API_PORT" ./run-tests.sh`

## Subagents

- **Coordinator**: never use `isolation: "worktree"`, `EnterWorktree`, or `git worktree add`. Configure `.metafs/config.json` + `sys warm` before fan-out, create one workspace per writer, brief `work_path`/`<ws>`/boundary (edit only `work_path`, run builds via `metafs exec --git-shim=readonly`, end with `snap`), then diff, export, merge, and `rm`.
- **Worker in `work/`**: `metafs` auto-discovers the host repo. Run `status`/`diff`/`snap`/leaf pooled `exec`; unjailed external CLI / `/swarm` workers (not jailed Antigravity `self` subagents) can also fork/remove child workspaces. Never `restore`/`rm` your active workspace.

## Rules

- No `.git` / `git init` in `work/`; never read/modify `<repo>/.metafs/` internals or `~/.metafs/{state,resources}.db*` (only `$METAFS_BINDINGS_FILE`); never symlink shared mutable build dirs or touch `.metafs/warm/`.
- Override repo defaults via `METAFS_SLOT_*`/CLI (`127.0.0.1`); never commit allocated ports/paths.
- Use direct `work_path` tools or `--no-slot` for reads, outer shells, agents, and dev servers. Never nest pooled `exec` (`METAFS_LEASE_MODE=pooled`), never bypass `SLOT_TIMEOUT` with `--no-slot`, never `lsof | kill -9`.
