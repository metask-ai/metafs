# Install MetaFS

## 1. Install on This Machine

MetaFS ships prebuilt binaries for `aarch64-macos` (Apple Silicon macOS), `x86_64-linux-musl`, and `aarch64-linux-musl`. (Other architectures require building from source with Zig `0.16.0`.)

Run from any directory:

```sh
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto
```

`--auto` verifies SHA-256 and installs:
- Binary: `~/.local/bin/metafs`
- Standalone skill: `~/.agents/skills/metafs/SKILL.md`
- Plugins for detected harnesses: Antigravity, Claude Code, Codex

To install a subset instead: omit `--auto` (CLI binary only), pass `--with-skill` / `--with-antigravity` / `--with-claude` / `--with-codex`, or run with `--uninstall`.

## 2. Verify & Hand Off

1. Confirm the binary works (`"ok": true`):
   ```sh
   ~/.local/bin/metafs --version --json
   ```
2. Check `command -v metafs`. If `~/.local/bin` is not in `PATH`, include the export line printed by the installer in your reply.
3. Confirm only the harnesses present on this machine:
   - **Antigravity**: `~/.gemini/config/plugins/metafs/plugin.json` exists.
   - **Claude Code**: `claude plugin list` shows `metafs@metafs` enabled.
   - **Codex**: `~/.codex/plugins/cache/metafs/metafs/` exists (or `codex mcp list` shows `metafs` enabled).
4. Reply in the user's language with the installed version, binary path, configured harnesses, and a reminder to start a new session (or reload plugins) so the plugin/skill activates.

## 3. Enable in a Git Repository (Later, Per Project)

When the user asks to enable or use MetaFS inside a specific Git repository:

```sh
cd <repo-dir> && metafs sys init
```

Once initialized, the active plugin or skill guides workspace creation (`metafs create`), execution (`metafs exec`), snapshots, diffing, export, and cleanup.

- **Optional for Codex**: to enable project-local `SessionStart` / `PreToolUse` hooks in that repo (reviewed via `/hooks`), run:
  ```sh
  curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --init-codex-hooks <repo-dir>
  ```

## Troubleshooting

- **Cloudflare R2 unreachable**:
  ```sh
  curl -fsSL https://raw.githubusercontent.com/metask-ai/metafs/main/install.sh | METAFS_BASE_URL=https://github.com/metask-ai/metafs/releases sh -s -- --auto
  ```
- **Claude Code requests interactive confirmation**: run `/plugin install metafs --marketplace ~/.local/share/metafs/marketplace`.
- **Uninstall**: `curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --uninstall`.
