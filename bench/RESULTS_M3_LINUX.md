# MetaFS Linux (`aarch64-linux-musl`) E2E & Release Packaging Report

> **Linux Support Status: Preview**
> `ext4`/`overlay` `copy_fallback` mode is verified end-to-end in `linux/arm64` Docker (`12/12 PASS` with both `--init` and non-`--init` PID 1). Native `btrfs`/`xfs` `FICLONE` block-level CoW and real loopback `pool init` (`mkfs.*` + `mount -o loop`) require a Linux host with `btrfs`/`xfs` kernel support and `CAP_SYS_ADMIN`, and have **not** been executed in this unprivileged container environment.

- **Commit tested**: `a1a9fbbfb8dbccaf0c6f735d9690ed4fdbf7e1ef` (`main`, `git_commit` embedded as `a1a9fbbfb8db`)
- **Reproduce**:
  ```bash
  ./scripts/build_release.sh --allow-dirty
  python3 -B bench/run_linux_e2e.py
  ```
- **Raw dataset**: [results_m3_linux.json](file:///Users/david/prj/Metafs/bench/results_m3_linux.json)
- **Script**: [run_linux_e2e.py](file:///Users/david/prj/Metafs/bench/run_linux_e2e.py) (stdlib-only Python 3.9+, extracts `metafs` directly from `dist/metafs-0.1.0-aarch64-linux-musl.tar.gz`)
- **Runtime**: Docker `27.5.1` (`linux/arm64`), `nginx:alpine` ephemeral `--rm` containers with `apk add --no-cache -q git python3 sqlite`
- **Container kernel / tools**: `Linux 6.18.58 #3 SMP Thu Nov 19 05:52:24 UTC 2026 aarch64 Linux`, `git version 2.54.1`, `2` CPUs, `MemTotal: 8018 MiB`, root FS `overlay`

## 1. Release Packaging (`scripts/build_release.sh --allow-dirty` on `a1a9fbb`)

All three targets built cleanly in `ReleaseSafe` with `-Dgit-commit=a1a9fbbfb8db` and `COPYFILE_DISABLE=1`. Every tarball contains strictly: `metafs`, `LICENSE`, `README.md`, `CHANGELOG.md`, `DESIGN.md`, `docs/JSON_SCHEMA_V1.md` (zero `._*` AppleDouble entries). `shasum -a 256 -c dist/SHA256SUMS.txt` passed for all three archives.

> Final signed/published release digests will be generated from the clean tagged commit via `./scripts/build_release.sh --check-tag` at tag `v0.1.0`. The digests below correspond strictly to the current `dist/` build from `a1a9fbb`.

| Artifact | Size (bytes) | SHA-256 | `shasum -c` |
| --- | ---: | --- | :---: |
| `metafs-0.1.0-aarch64-macos.tar.gz` | `1,464,279` | `bf72358d4e662e15a9acb08543b93a6129a6d345ab31484fe079e39ed518fcf8` | **OK** |
| `metafs-0.1.0-x86_64-linux-musl.tar.gz` | `4,898,150` | `c19ae60c6690c7ea486c7e6aaa83f0b683112745d1e53e413288d16ef91391c7` | **OK** |
| `metafs-0.1.0-aarch64-linux-musl.tar.gz` | `4,882,487` | `e65d013a1bdd33d90eec2a202eae495e44d7888f10c1cf706bb58a77c6ccf866` | **OK** |
| Extracted `aarch64-linux-musl` `metafs` binary | `15,709,048` | `f6821ce75e173c6d192e8a370351b5546de6c8457362dd900c9b00225c5e3bc6` | *(extracted & run)* |
| `SHA256SUMS.txt` | `309` | *(manifest)* | **OK** |

## 2. Linux Docker Matrix (`a1a9fbb` — `--init`: `12/12 PASS`, non-`--init`: `12/12 PASS`)

| Check | `--init` (`PID 1=init`) | non-`--init` (`PID 1=python3`) | Key Evidence (`a1a9fbb`) |
| --- | :---: | :---: | --- |
| `version_json` | **PASS** | **PASS** | `{"version":"0.1.0","git_commit":"a1a9fbbfb8db","zig_version":"0.16.0","sqlite_version":"3.55.0"}` |
| `init_and_fs_probe` | **PASS** | **PASS** | `fs_type: "ext4_fallback"`, `cow_capability: "copy_fallback"`, warning `"copy_fallback active: filesystem does not support native block-level CoW"` |
| `create_and_backend` | **PASS** | **PASS** | `create`, `list`, and `status` all report `backend_used: "copy_fallback"`, warning `"copy_fallback used"` |
| `pool_init_checks` | **PASS** | **PASS** | Valid `--dry-run` exit `0` (`size_bytes: 536870912`, `parent_fs_type: "other"`, `parent_cow_capability: "copy_fallback"`, `dry_run: true`, `mounted: false`, zero image created); `--path /`, `--path /tmp/..`, symlink parent, and symlink mount path all exit `2` `INVALID_PATH`; non-empty dir under `0o700` parent w/ fake `mkfs.btrfs` stub exits `3` `POOL_DIR_NOT_EMPTY` (`mkfs_stub_called: false`, `non_empty_img_created: false`) |
| `pool_untrusted_parent` | **PASS** | **PASS** | `0o777` non-sticky parent dir exits `2` `UNTRUSTED_PARENT_DIR` (`mkfs_stub_called: false`, `img_created: false`) |
| `pool_private_staging_linkat` | **PASS** | **PASS** | `0o700` parent dir: fake `mkfs.btrfs` ran inside `.metafs-pool-stage-*` (`mode: "0o700"`, `argv[1:] == ["-f", "./image.img"]`), `linkat` published `pool.img` (`268,435,456` B), `leftover_stages: []`, `mount -o loop` exited `5` `MOUNT_PERMISSION_REQUIRED` |
| `linux_proc_meminfo_slot_sizing` | **PASS** | **PASS** | `MemAvail=697 MiB` (`--init`) / `417 MiB` (non-`--init`), `cpus=2` -> `got_jobs=1` |
| `full_lifecycle` | **PASS** | **PASS** | `init` -> `create` -> `diff` (`1`) -> `checkpoint` (`seq=1`) -> `fork` -> `rollback` (`hello-linux-v2`) -> `commit` (`refs/heads/metafs/linux-export`); `fork`, `status ws2`, and `list ws2` all report `copy_fallback` + warning `"copy_fallback used"` |
| `exec_barrier_and_exit_42` | **PASS** | **PASS** | `rc=42`, `barrier_txt="n_6671b30427ed245f\|1"` (`--init`) / `"n_ee6b7671de8f4985\|1"` (non-`--init`) |
| `noslot_unpooled_exclusion` | **PASS** | **PASS** | `build_slot_leases` row `lease_mode='unpooled'`; live `rm --force` -> `rc=3 ACTIVE_BUILD_LEASE`, `rollback` -> `rc=3 ACTIVE_BUILD_LEASE` |
| `sigkill_pgid_survival_and_proc_stat` | **PASS** | **PASS** | `getdents64` `/proc` scan + `diff_ms=0` both runs; live grandchild keeps `alive_zombie_found=0` and blocks `rm --force` (`rc=3`); after grandchild killed: `--init` (`leader_pid=107`, `leader_state_after="gone"`) and non-`--init` (`leader_pid=106`, `leader_state_after="Z"` confirmed via `/proc/106/stat`) both reclaim cleanly (`repaired_zombies=1, repaired_healthy=true`), subsequent `rm --force` returns `rc=0` |
| `doctor_orphan_and_single_gc` | **PASS** | **PASS** | `.work.tmp.orphan-check` removed (`orphan_temp_dirs_removed=1`); single `gc --purge-tombstones --purge-warm-cache --json` returns `purge_warm_cache: true`, `tombstones_purged: 2`, `warm_caches_purged: 0`, `checkpoints_deleted: 2`, `refs/metafs` empty (`""`) |

## 3. Unverified / Preview Limitations

- Native Linux `btrfs` / `xfs` `FICLONE` reflink cloning and `btrfs_subvol` capability paths have **not** been executed on a live `btrfs`/`xfs` filesystem.
- Real `metafs pool init` execution through `mkfs.btrfs` / `mkfs.xfs` and `mount -o loop` has **not** been executed in this unprivileged `nginx:alpine` container (no `btrfs-progs` / `xfsprogs` / `CAP_SYS_ADMIN`); path validation, parent trust, private `0o700` staging + `fchdir` + `linkat` publish + cleanup, symlink rejection, empty-dir enforcement prior to `mkfs`, and `--dry-run` preview are verified above, and macOS `POOL_LINUX_ONLY` is covered by E2E 25.
