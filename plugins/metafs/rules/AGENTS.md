# MetaFS Workspace & Swarm Isolation Rules

- On repos where `METAFS_NODE_ID` is unset and `SessionStart` reported no MetaFS initialization, stay silent and do not invoke MetaFS tools unless the user asks.
- If `METAFS_NODE_ID` is set, load skill `metafs-workspace` before starting servers, running builds, or editing files; never run `git init` in `work/`.
- In a MetaFS-initialized repo (or when coordinating `/swarm` / parallel coding agents), load skill `metafs-swarm`.
- **Never** run `git worktree add` or spawn workers with `workspace: "share"` / `"branch"` in a MetaFS repo: call `metafs_prepare_worker` (or `metafs create <name> --from host`) first, then spawn workers with `workspace: "inherit"` pointed at `work_path`.
- Before landing worker changes, call `metafs_overview` to verify host `git status` stayed clean and no `Lease` or pending `Op` is blocking the node.
