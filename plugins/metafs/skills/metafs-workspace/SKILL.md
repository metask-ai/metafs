---
name: metafs-workspace
description: Four-dimensional Git workspace orchestrator on CoW — Isolation (Workspace & Snapshot DAG, clean branch export), Cache (WarmDir), Resource (Slot & Lease, HostEnvelope, --lock), and Trajectory (Markov Step ledger). Use instead of git worktree for parallel directories, parallel agents/subagents, or isolated builds/ports — and whenever METAFS_NODE_ID is set.
---

# MetaFS

Requires `git` and a repo with >=1 commit (skip for single-agent edits). State lives in `<repo>/.metafs/` (CoW storage substrate); host working tree, index, and `HEAD` stay untouched.

## Four Orthogonal Dimensions

- **Isolation (`Workspace` & Snapshot DAG)**: CoW dir at `<repo>/.metafs/nodes/<id>/work` (no `.git`) + `0444 ro-gitdir` one-way barrier (`--git-shim=readonly`). Strictly isolated inward; `snap` saves **tracked and non-ignored untracked files** (seeds survive `restore`); `pin` protects from `git gc`; `rm` keeps pins. Merges back to host ONLY via `export` (detached HEAD ok; stacked-fork auto-promotion & 3-way `--onto head` non-revert merge; pass `--onto base` for delta or on `EXPORT_MERGE_CONFLICT`).
- **Cache (`WarmDir`)**: Disposable, stat-metadata-fingerprinted performance hint outside Git version/verification truth (`.metafs/warm/dirs/<slug>/`; **never** content-hashed artifact provenance), flowing outward across branches via CoW and lossily LRU-evictable (`build.warm_max_mb`). Prefer gitignored `.metafs/config.json` over tracked `.metafs.json` (objects merge, arrays `exclude_dirs`/`warm_dirs` **replace** `.metafs.json`). Put disposable outputs (`dist`, `zig-out`, `.pytest_cache`) in `exclude_dirs`; put CoW-reusable build caches in `warm_dirs` — e.g. Cargo `{"path": "target", "exclude": ["debug/incremental", "tmp"]}` or Zig `{"path": ".zig-cache", "exclude": ["tmp"]}` (reuses `.zig-cache/o` C/object subtrees across paths while root Zig steps re-link). `exclude` is **relative to `path`**; `warm_dirs` are auto-excluded (do not duplicate in `exclude_dirs`). Even if host has the dir, `create --from host` starts cold (`miss`) until warmed via `sys warm`, `--copy-build-cache`, or clean pooled `exec` (`exit 0`, detached background harvest; in-flight cold harvests never block `create`). `warm_cache[].status == "hit"` means CoW seeded, **not** 100% compiler reuse. Never leave idle built workspaces resident like `git worktree` (a Git snapshot != full `Workspace` state):
  - **Branch park -> rm -> resume**: `metafs snap <ws> -m "<msg>" && metafs export <ws> --branch metafs/review/<ws> -m "<msg>" && metafs rm <ws>` -> resume with `metafs create <ws> --from host@metafs/review/<ws>` (bare `--branch review/<ws>` fails `INVALID_EXPORT_NAMESPACE`; bare `--from metafs/review/<ws>` fails `INVALID_REF`).
  - **Pin park -> rm -> resume (no host branch)**: `metafs snap <ws> -m "<msg>" && metafs pin <ws>@cursor <pin> && metafs rm <ws> --discard-unexported` -> resume with `metafs create <ws> --from pin:<pin> --seeds host` (or `--seeds none`; bare `pin <ws>` fails `INVALID_REF`, unexported `rm` requires `--discard-unexported`, and `--from pin:<pin>|<sha>` requires `--seeds`).
  - **Park/resume facet retention**: `export/pin -> rm -> create` preserves **Versioned** (`tracked` + `non-ignored untracked`), resets **Seed** to the `--seeds` source (losing workspace-mutated seeds and **Local-Ignored** files), **releases & reallocates `Slot/Port` bindings**, and re-seeds **WarmDir** from `.metafs/warm/` (dropping `exclude_dirs` and unharvested cache deltas).
  - **In-place dehydration (keeps workspace-mutated `Seed`, `Local-Ignored`, and live `Slot/Port`)**: `metafs snap <ws> -m "<msg>" && metafs restore <ws> <ws>@cursor --clean-build` (wipes `warm_dirs` + `exclude_dirs`; next pooled `exec` re-seeds `warm_dirs`).
- **Resource (`Slot & Lease` + `HostEnvelope`)**: `slots` -> `METAFS_SLOT_*`; `bindings` -> `$METAFS_BINDINGS_FILE` (`shared` untouched on `rm`; allocations freed on `rm`). Container `domain_id`- & cgroup v2/OS `HostEnvelope`-throttled pooled `exec` sets `METAFS_BUILD_JOBS`/`CARGO_BUILD_JOBS`/`CMAKE_BUILD_PARALLEL_LEVEL`/`MAKEFLAGS` (opportunistic idle CPU burst up to `global_max_jobs` when `used_pooled == 0` and both static `70%` & live `avail_ram_mb` cover `peer_reserve`, while recording `default_cap` in the lease ledger so arriving peers never starve — meaning concurrent arrival during a burst can transiently exceed `global_max_jobs` in effective threads; pass `--jobs N` or live `.metafs/config.json` `build.max_jobs_per_ws` for hard ceilings, or receive a `SLOT_TIMEOUT` Rejection Receipt when saturated); `--lock <name>[:count]` (config `resources`) sets `METAFS_LOCKS`.
- **Trajectory (`Step`)**: Markov transition edge (`before_digest -> act -> after_digest` + `verify_key` + `cost`), folding ~2ms zero-object-write `FastStateDigest`, local `.gitignore`d `seeds_digest` (excluding `warm_dirs`/`exclude_dirs`), cache seed provenance, and resource cost (`wait_ms`, `run_ms`, `cpu_ms`, `max_proc_rss_mb`) onto causal edges (`status`, `log`, `sys doctor`).

## Active Markov Control Laws

1. **Skip redundant verification**: Check `status --json` (`here.verified_commands`, scoped to `here.state_digest` + `here.seeds_digest` + `(git_shim, exact argv)`; `seeds_digest: null` fails closed). Skip ONLY an exact command in `here.verified_commands` while workspace files, local seeds, `--git-shim`, and external OS env/`PATH` toolchain (not fingerprinted by MetaFS) stay unchanged; historical `here.observed`/`log` rows alone never authorize skipping, and any newer failure revokes prior green qualification.
2. **Never blind-retry unchanged state (`ZERO_PROGRESS_RETRY`)**: If `here.failed_at_digest` / `status.warnings` shows a command already failed deterministically at the current `state_digest`, mutate files/seeds/flags or inspect `metafs log <ws> --json` before retrying.
3. **Size `--jobs` from `here.cost_priors` & `leases.envelope`**: When `here.cost_priors` shows high peak RSS (`max_proc_rss_mb > 900`), pass `--jobs <= recommended_max_jobs`.

## Commands

Pass `--json` (except live `exec`, which streams child output; `sys warm --json` redirects child stdout to stderr) and `--dry-run` to preview. Run `metafs help <cmd>` or `metafs help config` for flags, full config schema, and examples.

- **Isolation (`Workspace`)**: `sys init`, `create`, `fork`, `snap`, `restore`, `export`, `rm`, `pin`, `unpin`
- **Cache (`WarmDir`)**: `sys warm`, `sys gc [--purge-warm-cache]`
- **Resource (`Slot & Lease`)**: `exec`, `try`, `leases`, `env`, `sys lease revoke`, `sys resources ls|release`
- **Trajectory (`Step` & Observe)**: `status`, `log`, `ls`, `show`, `diff`, `refs`, `ops`, `sys doctor --repair`

## Examples

```sh
metafs sys init --json
printf '{"version":2,"exclude_dirs":["dist"],"warm_dirs":[{"path":"target","exclude":["debug/incremental","tmp"]}],"resources":{"db":1}}\n' > .metafs/config.json
metafs sys warm --from host --json -- cargo test --no-run
metafs create fix-a --from host --json && metafs create fix-b --from host --json
metafs exec fix-a --git-shim=readonly --lock db -- cargo test
metafs status fix-a --json && metafs log fix-a --limit 10 --json
metafs snap fix-a -m "fix-a passing" --json && metafs diff fix-a@base..fix-a --stat
metafs export fix-a --branch metafs/fix-a -m "fix: approach A" --json
git cherry-pick metafs/fix-a && metafs rm fix-a --json && metafs rm fix-b --discard-unexported --json && git branch -D metafs/fix-a
```

External CLI (`--no-slot` outer session): `metafs exec fix-a --no-slot --git-shim=readonly -- claude -p "<task>"`
Inside `work/` (`METAFS_NODE_ID` set): `metafs status fix-a --json` then `PORT="$METAFS_SLOT_API_PORT" ./run-tests.sh`

## Subagents

- **Coordinator**: never use `isolation: "worktree"`, `EnterWorktree`, or `git worktree add`. Configure `.metafs/config.json` + `sys warm` before fan-out, create one workspace per writer, brief `work_path`/`<ws>`/boundary + birth trajectory (`state_digest`, `seeds_digest`, `verified_commands`, `cost_priors`), then inspect `status`/`log`/`diff`, `export`, merge, and `rm`.
- **Worker in `work/`**: `metafs` auto-discovers the host repo. Follow the 3 Markov Control Laws (`status`/`log`), run `diff`/`snap`/leaf pooled `exec`; unjailed external CLI / `/swarm` workers (not jailed Antigravity `self` subagents) can also fork/remove child workspaces. Never `restore`/`rm` your active workspace.

## Rules

- No `.git` / `git init` in `work/`; never read/modify `<repo>/.metafs/` internals or `~/.metafs/{state,resources}.db*` (only `$METAFS_BINDINGS_FILE`); never symlink shared mutable build dirs or touch `.metafs/warm/`.
- Override repo defaults via `METAFS_SLOT_*`/CLI (`127.0.0.1`); never commit allocated ports/paths.
- Use direct `work_path` tools or `--no-slot` for reads, outer shells, agents, and dev servers. Never nest pooled `exec` (`METAFS_LEASE_MODE=pooled`), never bypass `SLOT_TIMEOUT` with `--no-slot`, never `lsof | kill -9`.
