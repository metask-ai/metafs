# Security Policy

## Security Scope

MetaFS operates directly on local Git repositories, workspace trees, SQLite WAL state, and (on Linux) optional loopback CoW pool images. Areas considered security-sensitive include:

- **FD-anchored filesystem containment**: Preventing TOCTOU symlink escape races during cloning (`cloneTreeAt`), recursive scanning/timestamp clamping (`walkDirNoFollow`), `fork --copy-build-cache`, and deletion (`removeSubtree`).
- **Linux `metafs pool init` privilege boundaries**: Validating path components, parent ownership and sticky-bit trust (`validateDirTrust`), private `0o700` staging directories, `O_CREAT | O_EXCL | O_NOFOLLOW` image creation, `fchdir`-anchored `mkfs`/`mount`, and `(st_dev, st_ino)` pinning prior to `linkat` and `mount`.
- **External Git plumbing containment**: Keeping workspace indexes and hidden refs (`refs/metafs/*`) isolated from the host working tree, HEAD, and checked-out branches, and rejecting submodules/nested `.git` directories.
- **Build-slot lease & warm cache integrity**: Preventing premature lease eviction on live wrapper PIDs or child process groups, and isolating `metafs warm` builds to immutable `B0` checkouts in an external sibling target directory.

### Out of Scope

- Multi-tenant hostile OS users sharing the same UID or `METAFS_HOME`.
- Running `metafs` as `root` against untrusted repository paths beyond `pool init`'s documented ownership/sticky-bit checks.
- Vulnerabilities in third-party compilers, build tools, or Git itself (report those upstream).

## Reporting a Vulnerability

Please **do not** open a public issue for security vulnerabilities.

Instead, use GitHub's **Private Vulnerability Reporting** ("Security" tab -> "Report a vulnerability") on this repository, including:
1. Affected version/commit and OS/filesystem (`macos`/`apfs`, `linux`/`ext4`/`btrfs`/`xfs`).
2. Minimal reproduction steps and expected vs. actual behavior.
3. Any relevant JSON output or stack traces (scrubbed of private paths or secrets).

We aim to acknowledge reports within 72 hours and coordinate a fix before public disclosure.
