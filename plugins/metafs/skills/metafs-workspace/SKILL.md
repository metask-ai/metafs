---
name: metafs-workspace
description: CoW workspace manager built on Git. Use instead of git worktree whenever a Git repo needs multiple parallel working directories, parallel coding agents/subagents, or isolated branches/builds/ports — and whenever METAFS_NODE_ID is set inside an active MetaFS workspace.
---

# MetaFS

## Concepts & Relations

- **Prerequisite**: requires `git` installed and a Git repository with at least one commit (`git init` + initial commit first if needed). Skip for single-agent edits in one checkout.
- **Host repo**: owns the Git object store and stores all MetaFS state locally under `<repo>/.metafs/`. MetaFS never modifies the host working tree, index, or `HEAD`.
- **Workspace**: a mutable native CoW directory at `<repo>/.metafs/nodes/<id>/work` (no `.git` inside `work/`), tracking `base` and `cursor` snapshots plus lifecycle-bound runtime bindings (`ports`, `dirs`, `env`, `METAFS_SLOT_*`, all freed on `rm`).
- **Snapshot & Root**: a `Snapshot` is an immutable Git commit of **tracked files only** (gitignored seeds/local files survive `restore`; build/runtime outputs are ephemeral; external `shared` paths are never deleted by `rm`). A snapshot survives `git gc` iff reachable from a `Root` (`refs/metafs/nodes/<id>/*` or a `pin`).
- **Export & Remove**: `export` writes a workspace's net diff as one clean commit onto a host Git branch; `rm` deletes the workspace, its runtime bindings, and its node roots while leaving pinned snapshots intact.
- **Lease & Op**: `Lease` throttles parallel builds inside `exec` (PGID-tracked); `Op` journals multi-step mutations so `sys doctor --repair` recovers crashes.

## Primitives & Addressing

Always pass `--json` for structured output (`op_id`, `effects`, `error.hint`, `warnings`). Add `--dry-run` to preview any mutation. Follow `error.hint` on failure instead of guessing.

- **Addressing**: live tree `host | <ws> | id:<node_id>` · immutable snapshot `<tree>@base|cursor|tip|ckpt-N | host@<rev> | pin:<name> | <sha>` · diff range `<a>..<b>`.
- **Setup**: `metafs sys init --json` (once per repo; optional `--adapters cpp,rust,zig`).
- **Lifecycle**: `create <ws> --from <tree|snapshot>` · `exec <ws> [--no-slot] --git-shim=readonly -- <cmd>` · `snap <ws> -m "<msg>"` · `restore <ws> <snapshot> --snap-first|--discard-changes` · `export <ws|snapshot> --branch <name> -m "<msg>"` · `rm <ws> [--discard-unexported]` · `pin <snapshot> <name>` / `unpin <name>`.
- **Observe & repair**: `ls --json` · `status <ws> --json` · `diff <a>..<b> [--stat]` · `refs --json` · `leases --json` · `ops --json` · `sys doctor --repair --json` · `sys gc --json`.
- **Per-workspace isolated resources (optional `.metafs.json`)**: when parallel workspaces would collide on ports, test DBs, or accounts, declare `"slots"` in `.metafs.json` (`kind: "port"` allocates a unique port in `20000–29999`, `"pool"` assigns one item from `values`, `"template"` interpolates `${slots.<key>}`; `scope: "host"` is machine-wide, `"project"` is repo-local). MetaFS assigns distinct values on `create`, injects them as `METAFS_SLOT_<KEY>` inside `exec` (and `$METAFS_BINDINGS_FILE`), and releases them on `rm`:
  `{"slots":{"api_port":{"kind":"port","scope":"host"},"db":{"kind":"pool","scope":"project","values":["pg-a","pg-b"]},"url":{"kind":"template","value":"http://127.0.0.1:${slots.api_port}"}}}`

## Examples

**Host orchestration (two parallel workspaces, land one approach):**
```sh
metafs sys init --json
metafs create fix-a --from host --json
metafs create fix-b --from host --json
metafs exec fix-a --git-shim=readonly -- <test-cmd>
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

## Rules

- **No `.git` in `work/`**: never run `git init` inside `work/` (raw `git` exits `128`; mutating `git` under `--git-shim=readonly` exits `126`).
- **Isolation boundary**: never read or modify `<repo>/.metafs/` internals or `~/.metafs/{state,resources}.db*` (only `$METAFS_BINDINGS_FILE`, mode `0444`, is readable).
- **Runtime overrides**: allocated `bindings` / `METAFS_SLOT_*` outrank repo defaults; override via CLI flags or env vars (bind `127.0.0.1`), never commit allocated ports or runtime paths into tracked files.
- **Exec pooling**: use `--no-slot` for outer long-lived shells, agents, and dev servers; keep default pooled `exec` for leaf builds/tests; never nest pooled `exec` when `METAFS_LEASE_MODE=pooled`, and never bypass `SLOT_TIMEOUT` with `--no-slot` or kill unknown host processes (`lsof | kill -9`).
