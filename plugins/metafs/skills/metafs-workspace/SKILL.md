---
name: metafs-workspace
description: CoW workspace manager built on Git. Use instead of git worktree whenever a Git repo needs multiple parallel working directories, parallel coding agents/subagents, or isolated branches/builds/ports — and whenever METAFS_NODE_ID is set inside an active MetaFS workspace.
---

# MetaFS

## Concepts & Relations

- **Prerequisite**: requires `git` installed and a Git repository with at least one commit (`git init` + initial commit first if needed). Skip for single-agent edits in one checkout.
- **Host repo**: owns the Git object store and stores all MetaFS state locally under `<repo>/.metafs/`. MetaFS never modifies the host working tree, index, or `HEAD`.
- **Workspace (Primitive 1 — Isolation)**: a mutable native CoW directory at `<repo>/.metafs/nodes/<id>/work` (no `.git` inside `work/`), tracking `base` and `cursor` snapshots plus lifecycle-bound runtime bindings (`ports`, `dirs`, `env`, `METAFS_SLOT_*`, all freed on `rm`). Ephemeral build directories are declared via `exclude_dirs` (or `warm_dirs`) in `.metafs.json` / gitignored `.metafs/config.json`.
- **Resource (Primitive 2 — Concurrency)**: static per-workspace `slots`/`bindings` plus pooled build slots (`Lease`, PGID-tracked, setting `METAFS_BUILD_JOBS`, `CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, `MAKEFLAGS`) and dynamic named locks (`--lock <name>[:count]`, default capacity `1`, configurable via `"resources": {"<name>": <cap>}`, deadlock-free alphabetical acquisition, canonical `METAFS_LOCKS`).
- **Cache (Primitive 3 — Warm Dirs)**: declarative `"warm_dirs": [{"path": "<dir>", "exclude": [...], "max_mb": N}]` in `.metafs.json` / `.metafs/config.json`. Snapshots live outside `work/` under `.metafs/warm/dirs/<slug>/`: CoW-seeded on `create`, atomically lazy-seeded before pooled `exec`, auto-harvested after clean exit `0`, and explicitly warmed via `sys warm`.
- **Snapshot & Root**: a `Snapshot` is an immutable Git commit of **tracked files only** (gitignored seeds/local files survive `restore`; ephemeral dirs are skipped; external `shared` paths are never deleted by `rm`). A snapshot survives `git gc` iff reachable from a `Root` (`refs/metafs/nodes/<id>/*` or a `pin`).
- **Export**: writes a workspace's net diff as one clean commit onto a host branch without touching the host working tree, index, or `HEAD` (works on detached HEAD too). Live `export <ws>` anchors at `public_base_sha`, so sibling workspaces merge/cherry-pick cleanly onto `main`. Exporting an immutable/pinned snapshot defaults to `--onto head` (full tree); pass `--onto base` for delta only.
- **Remove & Op**: `rm <ws>` deletes the workspace, its runtime bindings, and its node roots while leaving pinned snapshots intact (`--discard-unexported` drops unexported work). `Op` journals multi-step mutations so `sys doctor --repair` recovers crashes and zombie leases/locks.

## Primitives & Addressing

Always pass `--json` for structured output (`op_id`, `effects`, `error.hint`, `warnings`). Add `--dry-run` to preview any mutation. Follow `error.hint` on failure instead of guessing.

- **Addressing**: live tree `host | <ws> | id:<node_id>` · immutable snapshot `<tree>@base|cursor|tip|ckpt-N | host@<rev> | pin:<name> | <sha>` · diff range `<a>..<b>`.
- **Setup**: `metafs sys init --json` (once per repo; language-agnostic — v1 `adapters` / `--adapters` were removed in v2.0.0).
- **Lifecycle**: `create <ws> --from <tree|snapshot> [--seeds host|none|<ws>]` (`--seeds` **required** for `pin:<name>` or `<sha>`) · `exec <ws> [--jobs N] [--no-slot] [--lock <name>[:count]] [--lock-wait-timeout S] --git-shim=readonly -- <cmd>` · `snap <ws> -m "<msg>"` · `restore <ws> <snapshot> --snap-first|--discard-changes` · `export <ws|snapshot> --branch metafs/<name> -m "<msg>"` · `rm <ws> [--discard-unexported]` · `pin <snapshot> <name>` / `unpin <name>`.
- **Warm cache**: `sys warm [<ws>|--from host|<ws>] [--lock <name>[:count]] -- <cmd...>` (populates declared `warm_dirs`; `sys gc --purge-warm-cache` clears them).
- **Observe & repair**: `ls --json` · `status <ws> --json` · `diff <a>..<b> [--stat]` · `refs --json` · `leases --json` · `ops --json` · `sys doctor --repair --json` · `sys lease revoke <slot_id|lock:<id>> --ack-unsafe --json` · `sys gc --json`.
- **Optional config (`.metafs.json` committed / `.metafs/config.json` gitignored local overrides, `version: 2`)**: declare `exclude_dirs`, `warm_dirs`, `resources` (dynamic lock capacities), and per-workspace `slots` (`port` in `20000–29999`, `pool`, `template`, `const`; injected as `METAFS_SLOT_<KEY>` inside `exec` and `$METAFS_BINDINGS_FILE`, released on `rm`):
  `{"version":2,"exclude_dirs":["build"],"warm_dirs":[{"path":"target","exclude":["debug/incremental"],"max_mb":2048}],"resources":{"gpu":2,"db":1},"slots":{"api_port":{"kind":"port","scope":"host"},"db":{"kind":"pool","scope":"project","values":["pg-a","pg-b"]},"url":{"kind":"template","value":"http://127.0.0.1:${slots.api_port}"}}}`

## Examples

**Host orchestration (two parallel workspaces, land one approach):**
```sh
metafs sys init --json
metafs create fix-a --from host --json
metafs create fix-b --from host --json
metafs exec fix-a --git-shim=readonly --lock db -- <test-cmd>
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

- **Coordinator (Claude `Agent`, Codex `spawn_agent`, Swarm/Teamwork)**: never pass `isolation: "worktree"`, never use `EnterWorktree` or `git worktree add`. Provision one MetaFS workspace per writing subagent first (`metafs create <ws> --from <base> --json`), then brief each subagent with its exact `work_path` (`<repo>/.metafs/nodes/<id>/work`), workspace name `<ws>`, and boundary contract: read/edit **only inside `work_path`** (never `<host_root>` or sibling workspaces), run builds/tests via `metafs exec <ws> --git-shim=readonly -- <cmd>` (using `METAFS_SLOT_*`), and finish with `metafs snap <ws> -m "<msg>" --json` (let Coordinator diff, export, merge all winners, and `rm`).
- **Subagent / Worker inside `work/`**: stay strictly inside your assigned `work_path`. `metafs` auto-discovers the host repo directly from `work/`, so a subagent can run `status`, `diff`, `snap`, leaf pooled `exec`, and fork temporary child workspaces (`metafs create <child> --from <my-ws>`) for parallel sub-experiments before adopting the winning code back into its own `work_path` and removing its child workspaces. (Never run `metafs restore` or `metafs rm` on the workspace currently hosting your active `metafs exec` session — `ACTIVE_LEASE` protects live processes.)

## Rules

- **No `.git` in `work/`**: never run `git init` inside `work/` (raw `git` exits `128`; mutating `git` under `--git-shim=readonly` exits `126`).
- **Isolation boundary**: never read or modify `<repo>/.metafs/` internals or `~/.metafs/{state,resources}.db*` (only `$METAFS_BINDINGS_FILE`, mode `0444`, is readable).
- **Runtime overrides**: allocated `bindings` / `METAFS_SLOT_*` outrank repo defaults; override via CLI flags or env vars (bind `127.0.0.1`), never commit allocated ports or runtime paths into tracked files.
- **Exec pooling**: default pooled `exec` caps each invocation at `max(1, global_max / 2)` (leaving headroom for concurrent builds across workspaces and repos; override with `--jobs <N>` or `build.max_jobs_per_ws`). Reserve pooled `exec` for compiled builds and heavy test suites. Use direct `work_path` file/search tools when available, and pass `--no-slot` for lightweight read-only shell commands (`rg`, `ls`, `head`, `git log/status/diff`), outer shells, agents, and dev servers so they do not queue behind active builds. Never nest pooled `exec` when `METAFS_LEASE_MODE=pooled`, never bypass `SLOT_TIMEOUT` on heavy builds with `--no-slot`, and never kill unknown host processes (`lsof | kill -9`).
