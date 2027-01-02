# Install MetaFS (`v2.1.3`)

MetaFS is a sub-second Copy-on-Write (CoW) workspace, shared build-cache, resource-lease, and execution-trajectory manager built on top of Git — replacing `git worktree` whenever you need multiple parallel working directories or parallel coding agents in the same repository.

## 1. Install on This Machine

MetaFS ships prebuilt SHA-256-verified binaries for `aarch64-macos` (Apple Silicon macOS), `x86_64-linux-musl`, and `aarch64-linux-musl`. (Other architectures require building from source with Zig `0.16.0`.)

Run from any directory:

```sh
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto
```

`--auto` verifies SHA-256 and installs:
- Binary: `~/.local/bin/metafs` (`CLI v2` / `v2.1.3`)
- Standalone skill: `~/.agents/skills/metafs/SKILL.md`
- Plugins for detected harnesses: Antigravity, Claude Code, Codex

To install a subset instead: omit `--auto` (CLI binary only), pass `--with-skill` / `--with-antigravity` / `--with-claude` / `--with-codex`, or run with `--uninstall`.

## 2. Verify & Hand Off

1. Confirm the binary works (`"ok": true`) and check Git availability:
   ```sh
   ~/.local/bin/metafs --version --json
   git --version
   ```
   MetaFS depends on Git. If `git` is missing, tell the user to install Git before using MetaFS in any project.
2. Check `command -v metafs`. If `~/.local/bin` is not in `PATH`, include the export line printed by the installer in your reply.
3. Confirm only the harnesses present on this machine:
   - **Antigravity**: `~/.gemini/config/plugins/metafs/plugin.json` exists.
   - **Claude Code**: `claude plugin list` shows `metafs@metafs` enabled.
   - **Codex**: `~/.codex/plugins/cache/metafs/metafs/` exists (or `codex mcp list` shows `metafs` enabled).
4. Reply in the user's language with the installed version, binary path, configured harnesses, Git status (if missing), and a reminder to start a new session (or reload plugins) so the plugin/skill activates.

## 3. When & How to Enable in a Project

Use MetaFS in a project whenever a workflow calls for `git worktree`, multiple parallel working directories, parallel coding agents/subagents, or isolated side-by-side experiments in the same repository.

1. **Ensure Git is ready**: MetaFS builds on Git's object store and refs and cannot operate without Git. Install `git` if missing, and make sure the target project is a Git repository with at least one commit (run `git init` and make an initial commit first if needed).
2. **Initialize MetaFS once in that repository**:
   ```sh
   cd <repo-dir> && metafs sys init
   ```
3. Use MetaFS workspaces (`metafs create` / `metafs_prepare_worker`) instead of `git worktree`; the active plugin or skill guides execution (`metafs exec`), smart verification skip (`metafs status`), snapshots (`metafs snap`), diffing, clean branch export (`metafs export`), and cleanup (`metafs rm`).
4. **Optional for Codex**: to enable project-local `SessionStart` / `PreToolUse` hooks in that repo (reviewed via `/hooks`), run:
   ```sh
   curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --init-codex-hooks <repo-dir>
   ```

## Troubleshooting

- **Cloudflare R2 unreachable**:
  ```sh
  curl -fsSL https://raw.githubusercontent.com/metask-ai/metafs/main/install.sh | METAFS_BASE_URL=https://github.com/metask-ai/metafs/releases sh -s -- --auto
  ```
- **Claude Code requests interactive confirmation**: run `/plugin install metafs --marketplace ~/.local/share/metafs/marketplace`.
- **Upgrade later**: run `metafs update` (checks SHA-256 and updates the binary; supports `--check`, `--binary-only`, `--version <ver>`, `--dry-run`, `--json`, or re-run `install.sh --auto` to refresh harness plugins/skills).
- **Uninstall**: `curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --uninstall`.
