# Security Policy

Applies to **MetaFS `v2.0.0`** (`CLI v2`, `JSON_SCHEMA_V2` / `schema_version = 2`, project `<repo>/.metafs/state.db` `PRAGMA user_version = 5`, host `~/.metafs/resources.db` `PRAGMA user_version = 1`). There are zero `v1` compatibility aliases, zero language adapters, zero executable shell hooks in `.metafs.json`, and zero `--force` shims.

> **Positioning — Not an OS Security Sandbox**: MetaFS is a local CoW workspace manager and build-slot orchestrator (`git worktree`++) for trusted collaborating agents and developers. Neither `--git-shim=readonly` nor the Antigravity plugin `PreToolUse` path-remapping hook is an OS kernel sandbox (no Landlock/Seatbelt/container containment). If you execute untrusted or adversarial code, run the agent inside a container or VM.

## Security Scope

MetaFS operates directly on local Git repositories, project-local `<repo>/.metafs/` workspace trees, SQLite WAL state (project `state.db` + pure host-global `~/.metafs/resources.db` with zero project metadata), and (on Linux) optional loopback CoW pool images. Areas considered security-sensitive include:

- **FD-anchored filesystem containment**: Preventing TOCTOU symlink escape races during cloning (`cloneTreeAt` / `cloneTreeParallel` self-containment guard), recursive scanning/timestamp clamping (`walkDirNoFollow`), `create --copy-build-cache` / `fork --copy-build-cache`, `restore` (`--discard-changes`, `--clean-build`, `--clean-ignored`), and deletion (`removeSubtree`).
- **Linux `metafs sys pool init` privilege boundaries**: Validating path components, parent ownership and sticky-bit trust (`validateDirTrust`), private `0o700` staging directories, `O_CREAT | O_EXCL | O_NOFOLLOW` image creation, `fchdir`-anchored `mkfs`/`mount`, and `(st_dev, st_ino)` pinning prior to `linkat` and `mount`.
- **Two-layer `.git` barrier & external Git plumbing containment**: Shielding `<repo>/.metafs/` from host `git clean -fdx` (Layer 1 bare barrier) and blocking raw `git` inside `work/` with exit `128` (Layer 2 invalid gitfile); keeping workspace indexes, hidden refs (`refs/metafs/nodes/*`, `refs/metafs/pins/*`), and `ro-gitdir` isolated from the host working tree, `HEAD`, and checked-out branches; rejecting submodules/nested `.git` directories; and enforcing zero-bypass `export` guards against host/linked-worktree checked-out, rebasing, bisecting, and symbolic refs even with `--overwrite-ref` or `--allow-branch-namespace`.
- **Build-slot lease, dynamic lock, deletion, and warm cache integrity**: Enforcing `RepoNodeLock -> HostResourceLock -> single BEGIN IMMEDIATE` and preventing premature lease/lock eviction on live wrapper PIDs or child process groups (`ACTIVE_LEASE` blocks `rm` and `restore`; `sys lease revoke <slot_id|lock:<lock_id>> --ack-unsafe` is the explicit audited operator override for `indeterminate` leases/locks). `rm` requires `--discard-unexported` when `export_fresh == false`. Declarative `warm_dirs` enforce symlink-free containment strictly within canonical `work_path` on seed, lazy-seed, fingerprint, and harvest; `metafs sys warm` stages host builds in an isolated `.metafs/warm/.tmp-stage-<pid>-<seq>` directory (and `sys doctor --repair` skips temp dirs belonging to live PIDs). MetaFS never executes shell hooks from `.metafs.json` / `.metafs/config.json`.
- **Anti-footgun guardrails (non-sandbox)**:
  - **Opt-in read-only `git` shim (`--git-shim=readonly`)**: Prevents accidental AI agent `git` mutations, **not** an OS-level security sandbox. Inside the same OS user process, the real `git` binary and host `GIT_DIR` remain reachable if deliberately bypassed. `METAFS_GIT_SHIM_GIT_DIR` points at the workspace-scoped `<repo>/.metafs/nodes/<id>/ro-gitdir/` (directory `0755`, detached `HEAD` + canonical `commondir` files `0444`; **never** a GC root, **never** registered in `.git/worktrees/`). Mutating git commands, forbidden flags, and any missing, corrupt, or symlinked `ro-gitdir` **fail closed with exit `126`** (never falling back to host `repo.git_dir_path`). Known residuals include pre-configured host/global `.gitattributes` `filter.<driver>.clean`/`.smudge` scripts on read commands and `--git-common-dir` still exposing the host common dir.
  - **Antigravity plugin `PreToolUse` path-remapping guardrail (`plugins/metafs/`)**: Auto-remaps host paths to `work_path` and catches accidental tool-call slips in `invoke_subagent(TypeName: "self", Workspace: "inherit")`, **not** an OS kernel sandbox (dynamic scripts inside `sh` are not AST-checked, user hooks fail open on hook crash/timeout, and `/swarm` workers do not execute plugin `PreToolUse` hooks). Always verify host cleanliness with `metafs_overview` / `git status` before landing worker changes.

### Operational & Safety Notes

- Do **not** manually run `git gc --prune=now` on the host repository while active MetaFS workspaces or unpinned external `restore` operations are in flight (concurrent loose-object pruning races with Git itself). Run `metafs pin <snapshot> <name>` first when retaining snapshots across `rm` or external restores, and use `metafs sys doctor --repair` / `--rebuild-cache` after crashes.
- `metafs exec` and `metafs try` target **non-interactive batch commands** only (no `tcsetpgrp` interactive TTY job control). `try` auto-restores on non-zero exit or `SIGINT`/`SIGTERM` after waiting for child PGID exit and lease release; `SIGKILL` cannot auto-restore and prints a manual `metafs restore` hint.
- The Antigravity plugin (`plugins/metafs/`) provides a scoped stdio MCP server (`metafs_overview`, `metafs_prepare_worker`, `metafs_studio`, plus 3 app-only Studio tools) wrapping `CLI v2 --json`; a full standalone MCP server exposing every CLI subcommand remains out of scope.

### Out of Scope

- Adversarial or untrusted code containment (use Docker, Apple Virtualization, or a microVM).
- Multi-tenant hostile OS users sharing the same UID or host filesystem.
- Running `metafs` as `root` against untrusted repository paths beyond `sys pool init`'s documented ownership/sticky-bit checks.
- Vulnerabilities in third-party compilers, build tools, or Git itself (report those upstream).

## Reporting a Vulnerability

Please **do not** open a public issue for security vulnerabilities.

Instead, use GitHub's **Private Vulnerability Reporting** ("Security" tab -> "Report a vulnerability") on this repository, including:
1. Affected version/commit (`metafs --version --json`) and OS/filesystem (`macos`/`apfs`, `linux`/`ext4`/`btrfs`/`xfs`).
2. Minimal reproduction steps (using `CLI v2` commands) and expected vs. actual behavior.
3. Any relevant `--json` (`schema_version: 2`) output or stack traces (scrubbed of private paths or secrets).

We aim to acknowledge reports within 72 hours and coordinate a fix before public disclosure.
