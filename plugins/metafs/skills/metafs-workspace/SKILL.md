---
name: metafs-workspace
description: Sub-second Copy-on-Write (CoW) workspace manager built on Git — use whenever a task calls for git worktree, multiple parallel working directories, parallel coding agents/subagents, isolated rollbackable experiments, dynamic port/slot isolation, or pooled build throttling in a Git repo, AND whenever METAFS_NODE_ID is set inside a MetaFS workspace (enforces no git init in work/, dynamic bindings/METAFS_SLOT_* overrides, four-surface file rules, ro-gitdir shim, and deterministic error recovery).
---

# MetaFS (`CLI v2` / `JSON_SCHEMA_V2`)

MetaFS creates native CoW (`clonefile`/`FICLONE`) real directories under `<repo>/.metafs/` to replace `git worktree` — zero FUSE, zero cold-build penalty, and zero mutations to the host working tree, index, or `HEAD`.

## Mental Model & Prerequisites

Five orthogonal objects:
- **`Snapshot`**: immutable Git commit capturing **versioned (tracked) files only**.
- **`Workspace`**: mutable CoW directory + `base`/`cursor` pointers + `Binding` (`slot`, `namespace`, `ports`, `dirs`, `shared`, `env`, `slots`).
- **`Root`**: survival references (`refs/metafs/nodes/*` and user `refs/metafs/pins/*`); snapshot survival depends only on reachability from a `Root`.
- **`Lease`**: PGID-tracked build-slot lock preventing parallel compiler OOM storms.
- **`Op`**: crash-recoverable journal entry blocking conflicting mutations until converged by `sys doctor`.

**Prerequisites & scope**: requires `git` installed and a Git repository with at least one commit (run `git init` and make an initial commit first if needed). Skip MetaFS for ordinary single-agent edits in one checkout.

## 1. Mode Check (`METAFS_NODE_ID`)

- **`METAFS_NODE_ID` unset** → you are on the **host repo**; follow **Section 2 (Host Workflow)**.
- **`METAFS_NODE_ID` set** → you are inside **`<repo>/.metafs/nodes/<id>/work`**; follow **Section 3 (Inside-Workspace Contract)**.

## 2. Host Repo Workflow (Replacing `git worktree`)

```sh
# 1. Initialize once per Git repository (optional: --adapters cpp,rust,zig)
metafs sys init --json

# 2. Provision an isolated CoW workspace (auto-allocates slot, namespace, bindings/slots)
metafs create agent-1 --from host --json
# Or fork a workspace or immutable snapshot:
# metafs create child --from agent-1 --json
# metafs create retry --from agent-1@ckpt-1 --seeds host --json

# 3. Run leaf builds/tests under pooled Lease + read-only git shim (or use `try` to auto-restore on failure)
metafs exec agent-1 --git-shim=readonly -- <build-or-test-cmd>
metafs try agent-1 -- <risky-cmd>

# 4. Snapshot, inspect, and restore (never touches host working tree/HEAD)
metafs snap agent-1 -m "checkpoint note" --json
metafs status agent-1 --json
metafs diff agent-1@base..agent-1 --stat
metafs restore agent-1 agent-1@ckpt-1 --snap-first

# 5. Export winning commit to a standard Git branch, integrate, and delete in O(1)
metafs export agent-1 --branch metafs/agent-1 -m "feat: winner" --json
git cherry-pick metafs/agent-1   # or merge --ff-only
metafs rm agent-1 --json
# Retain a snapshot past `rm` first with: metafs pin agent-1@cursor keep-1
```

**Addressing cheat sheet**:
- **Live tree** (clones all four surfaces): `host`, `<ws>`, `id:<node_id>`
- **Immutable snapshot** (deterministic checkout): `<tree>@base|cursor|tip|ckpt-N`, `host@<git-rev>`, `pin:<name>`, `<sha>`
- **Range**: `<a>..<b>` (e.g. `metafs diff agent-1@base..agent-1`)

**External headless CLI agents (`claude` / `codex` / `agy`)**: always pass `--no-slot` on the outer agent session so inner leaf builds can acquire pooled `Lease` slots without hitting `NESTED_POOLED_EXEC`:
```sh
metafs exec agent-1 --no-slot --git-shim=readonly -- claude -p "<task>"
```

**Optional declarative `slots` in `.metafs.json`** (auto-resolved on `create`/`fork` into `runtime/<id>/bindings.{json,env}` and `METAFS_SLOT_*`, host ports default to `20000–29999`, freed on `rm`):
```json
{
  "slots": {
    "api_port": { "kind": "port", "scope": "host" },
    "db": { "kind": "pool", "scope": "project", "values": ["pg-a", "pg-b"] },
    "url": { "kind": "template", "value": "http://127.0.0.1:${slots.api_port}" }
  }
}
```

## 3. Inside-Workspace Contract (`METAFS_NODE_ID` Set)

- **Boundaries**: `work/` intentionally has **no `.git`** — never run `git init`. Raw `git` inside `work/` exits `128` via the two-layer barrier; under `--git-shim=readonly`, mutating `git` fails closed with exit `126`. Never read or modify `<repo>/.metafs/` internals (`state.db*`, `locks/`, `nodes/<other>`, `nodes/.git`, `.metafs/.git`, `warm/`, `ephemeral/`) or `~/.metafs/{state,resources}.db*`; only your own `$METAFS_BINDINGS_FILE` (`0444`) is readable.
- **Dynamic binding & `slots` override priority**: allocated `bindings` and `METAFS_SLOT_*` always outrank hardcoded repo defaults (`:3000`, `:5432`, `/tmp/*`). Override via **CLI args / env vars first**, then gitignored local config; **never** edit `$METAFS_BINDINGS_FILE` / `$METAFS_ENV_FILE` or write allocated ports/slots into Git-tracked files. Bind listeners to `127.0.0.1`.
- **Outer vs leaf `exec`**: long-lived shells/dev servers require `--no-slot`; reserve default pooled `exec` for leaf builds/tests. Never nest pooled `exec` when `METAFS_LEASE_MODE=pooled`.

| Surface | Path | Rules & Lifecycle |
| --- | --- | --- |
| Versioned | `work/` (tracked) | Edit freely; persist via `snap` / `export`; reverted by `restore`. |
| Seed / Local-Ignored | `work/` (gitignored) | Preserved across `restore`; `--clean-ignored` removes post-clone Local-Ignored only. |
| Ephemeral / Runtime | `build/`, `dirs.*` | Build outputs (`--clean-build` clears) and `runtime/<node_id>/` (wiped on `rm`). |
| Shared external | `shared.*` | `mode=ro` forbids write/delete/chmod; coordinate `mode=rw`. Never touched by `rm`. |

## 4. Observability, JSON Contract & Error Recovery

- **Read-only observability** (inspect before acting; never run `lsof | xargs kill -9`): `status <ws> --json`, `ls [--deleted] --json`, `show <ws|snapshot> --json`, `diff <a>..<b> [--stat]`, `refs [--node <ws>] [--pins]`, `ops [--all] [--node <ws>]`, `leases --json`.
- **Maintenance**: `sys doctor [--repair] [--rebuild-cache]`, `sys gc [--purge-warm-cache]`, `sys resources ls|release <owner_token>`, `sys lease revoke <slot_id> --ack-unsafe`.
- **JSON v2 & named exemptions**: mutating `--json` replies carry `op_id`, `dry_run`, and isomorphic `effects` (`--dry-run` previews identically). There is no `--force`; pass `--discard-changes`, `--snap-first`, `--discard-unexported`, `--overwrite-ref`, or `--allow-branch-namespace` explicitly.

| Code / Signal | Exit | Action |
| --- | --- | --- |
| `NOT_A_GIT_REPO` | `4` | Install Git if missing; `cd` into a Git repo with at least one commit (`git init` + initial commit first if needed). |
| `ACTIVE_LEASE` | `3` | Inspect `metafs leases --json` and wait for build exit; only escalate stuck dead/indeterminate leases to `sys lease revoke <slot_id> --ack-unsafe`. |
| `DIRTY_WORKTREE` | `3` | Run `metafs diff <ws>`; re-run `restore` with `--snap-first` or `--discard-changes`. |
| `SOURCE_DIRTY` | `3` | Drop `--no-snap-source` or run `metafs snap <src> -m "<msg>"` before `create --from <src>`. |
| `SLOT_RESOURCE_EXHAUSTED` | `3` | Remove unused workspaces (`metafs rm`) or inspect `metafs sys resources ls --json`. |
| `SEEDS_FLAG_REQUIRED` | `2` | Creating from `pin:<name>` or `<sha>` requires explicit `--seeds <tree>\|none`. |
| `SEED_SOURCE_DELETED` | `3` | Seed source workspace was deleted; re-run with explicit `--seeds <live_tree>\|none`. |
| `NESTED_POOLED_EXEC` | `3` | Run leaf command directly under current pooled env, or restart outer session with `--no-slot`. |
| `NODE_BUSY` | `3` | Inspect `metafs ops --node <ws> --json`; wait/retry once or run `metafs sys doctor --repair`. |
| `DISK_SPACE_LOW` | `5` | Run `metafs sys gc --json` or free disk space before lowering `min_free_disk_mb`. |
| `SLOT_TIMEOUT` | `6` | Pool saturated; inspect `metafs leases --json` or raise `--slot-wait-timeout <S>` (do not bypass with `--no-slot`). |
| `LOCAL_RESOURCE_POOL_FALLBACK` | warn | `~/.metafs/` unwritable or `METAFS_HOST_RESOURCES=local`; allocations stay project-local (no cross-project collision guard). |
| Port `probe != "free"` | warn | Do not kill unknown host processes or edit tracked files; pick a free port via CLI/env or ask the user. |
