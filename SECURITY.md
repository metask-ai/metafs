# Security Policy

Applies to **MetaFS `v1.0.0`** (`CLI v2`, `JSON_SCHEMA_V2` / `schema_version = 2`, SQLite `PRAGMA user_version = 4`). There are zero `v1` compatibility aliases or `--force` shims.

## Security Scope

MetaFS operates directly on local Git repositories, workspace trees, SQLite WAL state, and (on Linux) optional loopback CoW pool images. Areas considered security-sensitive include:

- **FD-anchored filesystem containment**: Preventing TOCTOU symlink escape races during cloning (`cloneTreeAt`), recursive scanning/timestamp clamping (`walkDirNoFollow`), `create --copy-build-cache` / `fork --copy-build-cache`, `restore` (`--discard-changes`, `--clean-build`, `--clean-ignored`), and deletion (`removeSubtree`).
- **Linux `metafs sys pool init` privilege boundaries**: Validating path components, parent ownership and sticky-bit trust (`validateDirTrust`), private `0o700` staging directories, `O_CREAT | O_EXCL | O_NOFOLLOW` image creation, `fchdir`-anchored `mkfs`/`mount`, and `(st_dev, st_ino)` pinning prior to `linkat` and `mount`.
- **External Git plumbing containment**: Keeping workspace indexes, hidden refs (`refs/metafs/nodes/*`, `refs/metafs/pins/*`), and `ro-gitdir` isolated from the host working tree, `HEAD`, and checked-out branches; rejecting submodules/nested `.git` directories; and enforcing zero-bypass `export` guards against host/linked-worktree checked-out, rebasing, bisecting, and symbolic refs even with `--overwrite-ref` or `--allow-branch-namespace`.
- **Build-slot lease, deletion, and warm cache integrity**: Enforcing `NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE` and preventing premature lease eviction on live wrapper PIDs or child process groups (`ACTIVE_LEASE` blocks `rm` and `restore`; `sys lease revoke <slot_id> --ack-unsafe` is the explicit audited operator override for `indeterminate` leases). `rm` requires `--discard-unexported` when `export_fresh == false`. `metafs sys warm` builds immutable `B0` checkouts in an external sibling target directory.
- **Opt-in read-only `git` shim (`--git-shim=readonly`)**: A defense-in-depth **guardrail against accidental AI Agent mutations**, **not** an OS-level security sandbox. Inside the same OS user process, the real `git` binary and host `GIT_DIR` remain reachable if an agent explicitly bypasses `PATH`. In `v1.0.0`, `METAFS_GIT_SHIM_GIT_DIR` points at the workspace-scoped `<node_dir>/ro-gitdir/` (directory `0755`, detached `HEAD` + canonical `commondir` files `0444`; **never** a GC root, **never** registered in `.git/worktrees/`). Mutating git commands, forbidden flags, and any missing, corrupt, or symlinked `ro-gitdir` **fail closed with exit `126`** (never falling back to host `repo.git_dir_path`). Known residuals include pre-configured host/global `.gitattributes` `filter.<driver>.clean`/`.smudge` scripts on read commands and `--git-common-dir` still exposing the host common dir.

### Operational & Safety Notes

- Do **not** manually run `git gc --prune=now` on the host repository while active MetaFS workspaces or unpinned external `restore` operations are in flight (concurrent loose-object pruning races with Git itself). Run `metafs pin <snapshot> <name>` first when retaining snapshots across `rm` or external restores, and use `metafs sys doctor --repair` / `--rebuild-cache` after crashes.
- `metafs exec` and `metafs try` target **non-interactive batch commands** only (no `tcsetpgrp` interactive TTY job control). `try` auto-restores on non-zero exit or `SIGINT`/`SIGTERM` after waiting for child PGID exit and lease release; `SIGKILL` cannot auto-restore and prints a manual `metafs restore` hint.
- MCP Server is out of scope for `v1.0.0` (deferred to `v1.1.0+`).

### Out of Scope

- Multi-tenant hostile OS users sharing the same UID or `METAFS_HOME`.
- Running `metafs` as `root` against untrusted repository paths beyond `sys pool init`'s documented ownership/sticky-bit checks.
- Vulnerabilities in third-party compilers, build tools, or Git itself (report those upstream).

## Reporting a Vulnerability

Please **do not** open a public issue for security vulnerabilities.

Instead, use GitHub's **Private Vulnerability Reporting** ("Security" tab -> "Report a vulnerability") on this repository, including:
1. Affected version/commit (`metafs --version --json`) and OS/filesystem (`macos`/`apfs`, `linux`/`ext4`/`btrfs`/`xfs`).
2. Minimal reproduction steps (using `CLI v2` commands) and expected vs. actual behavior.
3. Any relevant `--json` (`schema_version: 2`) output or stack traces (scrubbed of private paths or secrets).

We aim to acknowledge reports within 72 hours and coordinate a fix before public disclosure.
