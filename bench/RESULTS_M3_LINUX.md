# MetaFS Linux (`aarch64-linux-musl`) E2E & Release Packaging Report

> **Linux Support Status: Preview**
> `ext4`/`overlay` `copy_fallback` mode is verified end-to-end in `linux/arm64` Docker (`10/10 PASS` with both `--init` and non-`--init` PID 1). Native `btrfs`/`xfs` `FICLONE` block-level CoW and real loopback `pool init` (`mkfs.*` + `mount -o loop`) require a Linux host with `btrfs`/`xfs` kernel support and `CAP_SYS_ADMIN`, and have **not** been executed in this unprivileged container environment.

- **Commit tested**: `b01dc2661578ab921447334093e7541e993c8f78` (`main`, `git_commit` embedded as `b01dc2661578`)
- **Reproduce**:
  ```bash
  ./scripts/build_release.sh --allow-dirty
  python3 bench/run_linux_e2e.py
  ```
- **Raw dataset**: [results_m3_linux.json](file:///Users/david/prj/Metafs/bench/results_m3_linux.json)
- **Script**: [run_linux_e2e.py](file:///Users/david/prj/Metafs/bench/run_linux_e2e.py) (stdlib-only Python 3.9+, extracts `metafs` directly from `dist/metafs-0.1.0-aarch64-linux-musl.tar.gz`)
- **Runtime**: Docker `27.5.1` (`linux/arm64`), `nginx:alpine` ephemeral `--rm` containers with `apk add --no-cache -q git python3 sqlite`
- **Container kernel / tools**: `Linux 6.18.58 #3 SMP Thu Nov 19 05:52:24 UTC 2026 aarch64 Linux`, `git version 2.54.1`, `2` CPUs, `MemTotal: 8018 MiB`, root FS `overlay`

## 1. Release Packaging (`scripts/build_release.sh --allow-dirty` on `b01dc26`)

All three targets built cleanly in `ReleaseSafe` with `-Dgit-commit=b01dc2661578` and `COPYFILE_DISABLE=1`. Every tarball contains strictly: `metafs`, `LICENSE`, `README.md`, `CHANGELOG.md`, `DESIGN.md`, `docs/JSON_SCHEMA_V1.md` (zero `._*` AppleDouble entries). `shasum -a 256 -c dist/SHA256SUMS.txt` passed for all three archives.

> Final signed/published release digests will be generated from the clean tagged commit via `./scripts/build_release.sh --check-tag` at tag `v0.1.0`. The digests below correspond strictly to the current `dist/` build from `b01dc26`.

| Artifact | Size (bytes) | SHA-256 | `shasum -c` |
| --- | ---: | --- | :---: |
| `metafs-0.1.0-aarch64-macos.tar.gz` | `1,458,046` | `60f99a5fdca5260d06fc761e0f21e86ef28e56f2905e18ecb66979c34a8bbf32` | **OK** |
| `metafs-0.1.0-x86_64-linux-musl.tar.gz` | `4,872,683` | `b187656a4a6f4958ecbddb0c53c6abeede4d8781762a9291fb3c341ee28fb9cf` | **OK** |
| `metafs-0.1.0-aarch64-linux-musl.tar.gz` | `4,848,543` | `115fa9747be0a0130eae981f16931d1bca0d1fcc29ba85696bf9488ee6a58cd4` | **OK** |
| Extracted `aarch64-linux-musl` `metafs` binary | `15,512,072` | `badb76f31ba368270728fad2c7336f422e54fc00722d0e923c8f9437d20890cf` | *(extracted & run)* |
| `SHA256SUMS.txt` | `309` | *(manifest)* | **OK** |

## 2. Linux Docker Matrix (`b01dc26` — `--init`: `10/10 PASS`, non-`--init`: `10/10 PASS`)

| Check | `--init` (`PID 1=init`) | non-`--init` (`PID 1=python3`) | Key Evidence (`b01dc26`) |
| --- | :---: | :---: | --- |
| `version_json` | **PASS** | **PASS** | `{"version":"0.1.0","git_commit":"b01dc2661578","zig_version":"0.16.0","sqlite_version":"3.55.0"}` |
| `init_and_fs_probe` | **PASS** | **PASS** | `fs_type: "ext4_fallback"`, `cow_capability: "copy_fallback"`, warning `"copy_fallback active: filesystem does not support native block-level CoW"` |
| `create_and_backend` | **PASS** | **PASS** | `create`, `list`, and `status` all report `backend_used: "copy_fallback"`, warning `"copy_fallback used"` |
| `pool_init_checks` | **PASS** | **PASS** | Valid `--dry-run` exit `0` (`size_bytes: 536870912`, `parent_fs_type: "other"`, `parent_cow_capability: "copy_fallback"`, `mounted: false`, zero image created); `--path /`, `--path /tmp/..`, symlink parent, and symlink mount path all exit `2` `INVALID_PATH`; non-empty dir w/ fake `mkfs.btrfs` stub exits `3` `POOL_DIR_NOT_EMPTY` (`mkfs_stub_called: false`, `non_empty_img_created: false`) |
| `linux_proc_meminfo_slot_sizing` | **PASS** | **PASS** | `MemAvail=978 MiB` (`--init`) / `378 MiB` (non-`--init`), `cpus=2` -> `got_jobs=1` |
| `full_lifecycle` | **PASS** | **PASS** | `init` -> `create` -> `diff` (`1`) -> `checkpoint` (`seq=1`) -> `fork` -> `rollback` (`hello-linux-v2`) -> `commit` (`refs/heads/metafs/linux-export`); `fork`, `status ws2`, and `list ws2` all report `copy_fallback` + warning `"copy_fallback used"` |
| `exec_barrier_and_exit_42` | **PASS** | **PASS** | `rc=42`, `barrier_txt="n_2914688f2ea6825b\|1"` (`--init`) / `"n_207c1620a489335f\|1"` (non-`--init`) |
| `noslot_unpooled_exclusion` | **PASS** | **PASS** | `build_slot_leases` row `lease_mode='unpooled'`; live `rm --force` -> `rc=3 ACTIVE_BUILD_LEASE`, `rollback` -> `rc=3 ACTIVE_BUILD_LEASE` |
| `sigkill_pgid_survival_and_proc_stat` | **PASS** | **PASS** | `diff_ms=0` both runs; live grandchild keeps `alive_zombie_found=0` and blocks `rm --force` (`rc=3`); after grandchild killed: `--init` (`leader_pid=103`, `leader_state_after="gone"`) and non-`--init` (`leader_pid=102`, `leader_state_after="Z"` confirmed via `/proc/102/stat`) both reclaim cleanly (`repaired_zombies=1, repaired_healthy=true`), subsequent `rm --force` returns `rc=0` |
| `doctor_orphan_and_single_gc` | **PASS** | **PASS** | `.work.tmp.orphan-check` removed (`orphan_temp_dirs_removed=1`); single `gc --purge-tombstones --purge-warm-cache --json` returns `purge_warm_cache: true`, `tombstones_purged: 2`, `warm_caches_purged: 0`, `checkpoints_deleted: 2`, `refs/metafs` empty (`""`) |

## 3. Unverified / Preview Limitations

- Native Linux `btrfs` / `xfs` `FICLONE` reflink cloning and `btrfs_subvol` capability paths have **not** been executed on a live `btrfs`/`xfs` filesystem.
- Real `metafs pool init` execution through `mkfs.btrfs` / `mkfs.xfs` and `mount -o loop` has **not** been executed in this unprivileged `nginx:alpine` container (no `btrfs-progs` / `xfsprogs` / `CAP_SYS_ADMIN`); path validation, symlink rejection, empty-dir enforcement prior to `mkfs`, and `--dry-run` preview are verified above, and macOS `POOL_LINUX_ONLY` is covered by E2E 25.
