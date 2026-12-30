---
name: metafs-workspace
description: CoW workspace manager built on Git with three primitives — Isolation (parallel workspaces and clean branch export), Resource (per-workspace slots/ports, pooled build leases, and dynamic --lock mutexes), and Cache (declarative warm_dirs CoW caching). Use instead of git worktree whenever a Git repo needs multiple parallel working directories, parallel coding agents/subagents, or isolated branches/builds/ports — and whenever METAFS_NODE_ID is set inside an active MetaFS workspace.
---

# MetaFS

## Three Primitives & Relations

- **Prerequisite & Host**: requires `git` installed and a Git repository with at least one commit (`git init` + initial commit first). Skip for single-agent edits in one checkout. All MetaFS state lives locally under `<repo>/.metafs/`; MetaFS never modifies the host working tree, index, or `HEAD`.
- **1. Isolation (`Workspace`, `Snapshot`, `Root`, `Export`, `Op`)**: each workspace is a native CoW directory at `<repo>/.metafs/nodes/<id>/work` (no `.git` inside `work/`). A `Snapshot` is an immutable Git commit of **tracked files only** (gitignored seeds/local files survive `restore`; external `shared` paths are never deleted on `rm`) kept alive by a `Root` (`refs/metafs/nodes/<id>/*` or `pin`). `export` writes one clean commit onto a host branch (works on detached HEAD): live `export <ws>` anchors at `public_base_sha` for clean sibling merges; exporting an immutable/pinned snapshot defaults to `--onto head` (full tree), pass `--onto base` for delta only. `rm <ws>` deletes the workspace and node roots while keeping pins (`--discard-unexported` drops unexported work). `Op` journals mutations so `sys doctor --repair` recovers crashes and zombie leases/locks.
- **2. Resource (Static `slots`/`bindings` + Dynamic `Lease`/`--lock`)**: per-workspace `slots`/`bindings` assign `port` (`20000–29999`), `pool`, `template`, and `const` values (injected as `METAFS_SLOT_<KEY>` and `$METAFS_BINDINGS_FILE` mode `0444`, freed on `rm`). Pooled build slots (`Lease`, PGID-tracked) throttle heavy builds and set `METAFS_BUILD_JOBS`, `CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, and `MAKEFLAGS`. Shared scarce resources use `--lock <name>[:count]` (default capacity `1`, declared via `"resources": {"<name>": <cap>}`, deadlock-free alphabetical acquisition, canonical `METAFS_LOCKS`, `--lock-wait-timeout S`).
- **3. Cache (`exclude_dirs` vs `warm_dirs`)**: configure via committed `.metafs.json` (team-shared) or gitignored `.metafs/config.json` (local overrides merged on top — prefer this for machine-local cache tuning). Put disposable outputs to skip on clone/diff/snap in `exclude_dirs` (e.g. `zig-out`, `dist`, `.pytest_cache`). Put reusable build caches in `warm_dirs: [{"path":"<dir>","exclude":[...],"max_mb":N}]` (excluding volatile scratch like `tmp/` or `debug/incremental`; bounded globally by `build.warm_max_mb`, default `4096`, `0` disables pruning). Snapshots live outside `work/` under `.metafs/warm/dirs/<slug>/`: CoW-seeded on `create` (inspect `data.warm_cache` for `hit`/`miss`/`skipped`/`error`), atomically lazy-seeded before pooled `exec`, auto-harvested after clean exit `0`, explicitly pre-warmed via `sys warm` (stages from `host` by default; fails with `NO_WARM_DIRS_CONFIGURED` if `warm_dirs` is unset), and purged via `sys gc --purge-warm-cache`.

## Commands & Addressing

Always pass `--json` (`op_id`, `effects`, `error.hint`, `warnings`). Add `--dry-run` to preview any mutation. Follow `error.hint` instead of guessing.

- **Addressing**: live tree `host | <ws> | id:<node_id>` · immutable snapshot `<tree>@base|cursor|tip|ckpt-N | host@<rev> | pin:<name> | <sha>` · diff range `<a>..<b>`.
- **Isolation**: `sys init --json` · `create <ws> --from <tree|snapshot> [--seeds host|none|<ws>]` (`--seeds` **required** for `pin:<name>` or `<sha>`) · `snap <ws> -m "<msg>"` · `restore <ws> <snapshot> --snap-first|--discard-changes` · `export <ws|snapshot> --branch metafs/<name> -m "<msg>" [--onto head|base]` · `rm <ws> [--discard-unexported]` · `pin <snapshot> <name>` / `unpin <name>`.
- **Resource**: `exec <ws> [--jobs N] [--no-slot] [--lock <name>[:count]] [--lock-wait-timeout S] --git-shim=readonly -- <cmd>` · `leases --json` · `sys lease revoke <slot_id|lock:<id>> --ack-unsafe --json`.
- **Cache**: `sys warm [<ws>|--from host|<ws>] [--jobs N] [--no-slot] [--lock <name>[:count]] [--lock-wait-timeout S] -- <cmd...>` · `sys gc [--purge-warm-cache] --json`.
- **Observe & repair**: `ls --json` · `status <ws> --json` · `diff <a>..<b> [--stat]` · `refs --json` · `ops --json` · `sys doctor --repair --json`.
- **Config (`.metafs.json` / gitignored `.metafs/config.json`, `version: 2`)**:
  `{"version":2,"exclude_dirs":["zig-out","dist"],"warm_dirs":[{"path":"target","exclude":["debug/incremental","tmp"],"max_mb":2048}],"build":{"warm_max_mb":4096},"resources":{"gpu":2,"db":1},"slots":{"api_port":{"kind":"port","scope":"host"},"db":{"kind":"pool","scope":"project","values":["pg-a","pg-b"]},"url":{"kind":"template","value":"http://127.0.0.1:${slots.api_port}"}}}`

## Examples

**Compiled repo full loop (configure Cache, pre-warm, fan out, lock, merge, clean up):**
```sh
metafs sys init --json
cat > .metafs/config.json <<'EOF'
{"version":2,"exclude_dirs":["dist"],"warm_dirs":[{"path":"target","exclude":["debug/incremental","tmp"],"max_mb":2048}],"resources":{"db":1}}
EOF
metafs sys warm --from host --json -- cargo test --no-run
metafs create fix-a --from host --json            # check data.warm_cache[0].status == "hit"
metafs create fix-b --from host --json
metafs exec fix-a --git-shim=readonly --lock db -- cargo test
metafs snap fix-a -m "fix-a passing" --json
metafs diff fix-a@base..fix-a --stat
metafs export fix-a --branch metafs/fix-a -m "fix: approach A" --json
git cherry-pick metafs/fix-a
metafs rm fix-a --json && metafs rm fix-b --discard-unexported --json && git branch -D metafs/fix-a
```

**External CLI agent inside a workspace (`--no-slot` on outer session so inner builds can pool):**
```sh
metafs exec fix-a --no-slot --git-shim=readonly -- claude -p "<task>"
```

**Inside a workspace (`METAFS_NODE_ID` is set):**
```sh
metafs status fix-a --json                       # inspect assigned ports, slots, dirty files
PORT="$METAFS_SLOT_API_PORT" ./run-tests.sh      # override defaults via env/CLI, never edit tracked files
```

## Parallel Subagents & Directory Awareness

- **Coordinator (Claude `Agent`, Codex `spawn_agent`, Swarm/Teamwork)**: never pass `isolation: "worktree"`, never use `EnterWorktree` or `git worktree add`. On compiled/monorepo repos without config, write gitignored `.metafs/config.json` (`exclude_dirs`, `warm_dirs`, scarce `resources`) and optionally run `metafs sys warm --from host --json -- <build-cmd>` before provisioning workers. Create one workspace per writing subagent (`metafs create <ws> --from <base> --json`), verify `data.warm_cache`, then brief each subagent with its exact `work_path`, workspace name `<ws>`, and boundary contract: edit **only inside `work_path`**, run builds/tests via `metafs exec <ws> --git-shim=readonly -- <cmd>` (using `METAFS_SLOT_*`), and finish with `metafs snap <ws> -m "<msg>" --json` (let Coordinator diff, export, merge winners, and `rm`).
- **Subagent / Worker inside `work/`**: stay strictly inside your assigned `work_path`. `metafs` auto-discovers the host repo from `work/`, so a subagent can run `status`, `diff`, `snap`, leaf pooled `exec`, and fork temporary child workspaces (`metafs create <child> --from <my-ws>`) before adopting the winning code back into its own `work_path` and removing its child workspaces. (Never run `metafs restore` or `metafs rm` on the workspace hosting your active `metafs exec` session — `ACTIVE_LEASE` protects live processes.)

## Rules

- **No `.git` in `work/`**: never run `git init` inside `work/` (raw `git` exits `128`; mutating `git` under `--git-shim=readonly` exits `126`).
- **Isolation boundary**: never read or modify `<repo>/.metafs/` internals or `~/.metafs/{state,resources}.db*` (only `$METAFS_BINDINGS_FILE`, mode `0444`, is readable).
- **Cache hygiene**: put machine-local cache config in gitignored `.metafs/config.json` (not tracked `.metafs.json`); put disposable outputs (`zig-out`, `dist`) in `exclude_dirs` and exclude volatile subdirs (`tmp/`, `debug/incremental`) from `warm_dirs`; never share mutable build dirs via symlinks or touch `.metafs/warm/` directly; inspect `data.warm_cache` on `create` to verify `hit`; remember auto-harvest runs only on clean exit `0` of pooled `exec`.
- **Runtime overrides**: allocated `bindings` / `METAFS_SLOT_*` outrank repo defaults; override via CLI flags or env vars (bind `127.0.0.1`), never commit allocated ports or runtime paths into tracked files.
- **Exec pooling**: default pooled `exec` caps each invocation at `max(1, global_max / 2)` (override with `--jobs <N>` or `build.max_jobs_per_ws`). Reserve pooled `exec` for compiled builds and heavy test suites; use direct `work_path` file/search tools when available, and pass `--no-slot` for lightweight reads (`rg`, `ls`, `head`, `git log/status/diff`), outer shells, agents, and dev servers. Never nest pooled `exec` when `METAFS_LEASE_MODE=pooled`, never bypass `SLOT_TIMEOUT` on heavy builds with `--no-slot`, and never kill unknown host processes (`lsof | kill -9`).
