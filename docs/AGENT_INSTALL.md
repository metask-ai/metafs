# MetaFS — Agent Installation Runbook

Machine-level installation instructions for AI coding agents. Safe to run from any directory (including `~` or non-Git directories).

## Hard Rules (Read First)

- **Install only — do NOT initialize any repository.** Do **not** run `metafs sys init`, `metafs create`, or modify files in the current working directory. Per-project initialization happens later, only when the user asks to use MetaFS inside a specific Git repository.
- **Do NOT clone the MetaFS repo** unless building from source on an unsupported architecture.
- **Do NOT edit `~/.codex/hooks.json` or shell rc files** (`.zshrc`, `.bashrc`, `.profile`) without asking the user.

## Supported Prebuilt Targets

- `aarch64-macos` (Apple Silicon macOS)
- `x86_64-linux-musl`
- `aarch64-linux-musl`

If `uname -s` / `uname -m` is not one of these (e.g., Intel macOS `x86_64`), stop and tell the user prebuilt binaries are unavailable and source builds require exact Zig `0.16.0`.

## Step 1 — Install

Run:

```sh
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto
```

What `--auto` installs (SHA-256 verified, zero `sudo`/`jq`/`Zig`, never creates `~/.metafs/`):
- Binary: `~/.local/bin/metafs`
- Standalone skill: `~/.agents/skills/metafs/SKILL.md`
- Auto-detected plugins (only when the harness is present): Antigravity, Claude Code, Codex

Only if the user explicitly asks for a subset or removal: drop `--auto` (CLI binary only), pass `--with-skill` / `--with-antigravity` / `--with-claude` / `--with-codex`, or run with `--uninstall`.

## Step 2 — Verify

1. Confirm binary works and reports `"ok": true`:
   ```sh
   ~/.local/bin/metafs --version --json
   ```
2. Check whether `~/.local/bin` is in `PATH`:
   ```sh
   command -v metafs
   ```
   If missing, include the `PATH` export command from installer output in your reply (do not edit shell rc files silently).
3. Verify only the harnesses present on this machine:
   - **Antigravity**: `~/.gemini/config/plugins/metafs/plugin.json` exists.
   - **Claude Code**: `claude plugin list` shows `metafs@metafs` enabled.
   - **Codex**: `~/.codex/plugins/cache/metafs/metafs/` exists (or `codex mcp list` shows `metafs` enabled).

## Step 3 — Report to User

Reply in the user's language with:
1. Installed MetaFS version, binary path, and which harness plugins/skills were configured.
2. Tell the user to **start a fresh session (or reload plugins)** so the plugin/skill activates.
3. Explain that **no repository was initialized** — when they open a Git repository and ask for parallel/isolated workspaces, the plugin/skill will guide `metafs sys init` and workspace creation automatically.
4. *(Only if Codex is installed)*: mention optional project-local hooks via `curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --init-codex-hooks <repo-dir>` (approved via `/hooks`).

## Troubleshooting

- **Cloudflare R2 unreachable**: retry with `curl -fsSL https://raw.githubusercontent.com/metask-ai/metafs/main/install.sh | METAFS_BASE_URL=https://github.com/metask-ai/metafs/releases sh -s -- --auto`.
- **Claude Code CLI requires interactive confirmation**: ask the user to run `/plugin install metafs --marketplace ~/.local/share/metafs/marketplace`.
- **Uninstall**: `curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --uninstall`.
