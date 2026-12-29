# MetaFS Workspace & Swarm Isolation Rules

- On repos where `METAFS_NODE_ID` is unset and `SessionStart` reported no MetaFS initialization, stay silent and do not invoke MetaFS tools unless the user asks.
- If `METAFS_NODE_ID` is set, load skill `metafs-workspace` before starting servers, running builds, or editing files; never run `git init` in `work/`.
- In a MetaFS-initialized repo (or when coordinating parallel coding agents / `/swarm`), load skill `metafs-swarm`.
- **Never** run `git worktree add` or spawn workers with `workspace: "share"` / `"branch"` in a MetaFS repo: provision via `metafs_prepare_worker` (or `metafs create <name> --from host`) first, then use `workspace: "inherit"`.
- Isolation modes (anti-footgun guardrails, NOT an OS security sandbox):
  1. **Path-Remapping Guardrail (Recommended)**: `invoke_subagent(TypeName: "self", Workspace: "inherit")` with `worker_brief` — `PreToolUse` auto-remaps host paths to `work_path`, guards write-root/symlinks and `.git`/`.metafs` internals, blocks nested spawns/control-plane tools, and wraps shell commands in `metafs exec` (harness-layer guardrail, not a kernel sandbox).
  2. **Scoped Process Env + Read-Only Git Shim (External CLI)**: `metafs exec <ws> --no-slot --git-shim=readonly -- agy|claude` — sets `cwd = work_path`, scrubs `GIT_*`, and attaches detached `ro-gitdir` (guardrail, not a kernel sandbox).
  3. **Cooperative `/swarm`**: `swarm(action: "add", workspace: "inherit")` — brief-guided file edits + `metafs exec` for shell (`/swarm` workers do not execute `PreToolUse` hooks).
- Before landing worker changes, call `metafs_overview` to verify host `git status` stayed clean and no `Lease` or pending `Op` is blocking the node.
