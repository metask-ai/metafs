# MetaFS Workspace & Swarm Isolation Rules

- On repos where `METAFS_NODE_ID` is unset and `SessionStart` reported no MetaFS initialization, stay silent and do not invoke MetaFS tools unless the user asks.
- If `METAFS_NODE_ID` is set, load skill `metafs-workspace` before starting servers, running builds, or editing files; never run `git init` in `work/`.
- In a MetaFS-initialized repo (or when coordinating parallel coding agents / `/swarm`), load skill `metafs-swarm`.
- **Never** run `git worktree add` or spawn workers with `workspace: "share"` / `"branch"` in a MetaFS repo: provision via `metafs_prepare_worker` (or `metafs create <name> --from host`) first, then use `workspace: "inherit"`.
- Isolation modes (enforcement levels):
  1. **Hard Path-Jail (Recommended)**: `invoke_subagent(TypeName: "self", Workspace: "inherit")` with `worker_brief` — `PreToolUse` remaps host paths to `work_path`, enforces symlink-resolved write-root containment, blocks host `.git`/control-plane tools/nested spawns/`agy-fast` shell bypasses/forbidden `metafs`/shim downgrades, fails closed on deleted `work_path`, and wraps shell commands in `metafs exec` (harness-layer jail, not an OS kernel sandbox; safe even for `flash` models).
  2. **Hard OS Isolation (External CLI)**: `metafs exec <ws> --no-slot --git-shim=readonly -- agy|claude` — OS-level `cwd` and read-only gitdir enforcement.
  3. **Cooperative `/swarm`**: `swarm(action: "add", workspace: "inherit")` — shell hard-isolated via `metafs exec`, file layer brief-enforced + `metafs_overview` post-check (`/swarm` workers do not execute `PreToolUse` hooks).
- Before landing worker changes, call `metafs_overview` to verify host `git status` stayed clean and no `Lease` or pending `Op` is blocking the node.
