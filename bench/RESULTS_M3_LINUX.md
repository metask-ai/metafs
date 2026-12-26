# MetaFS Linux (`aarch64-linux-musl`) E2E & Release Packaging Report

> **Linux Support Status: Preview**
> `ext4`/`overlay` `copy_fallback` mode is verified end-to-end in `linux/arm64` Docker (`12/12 PASS` with both `--init` and non-`--init` PID 1). Native `btrfs`/`xfs` `FICLONE` block-level CoW and real loopback `pool init` (`mkfs.*` + `mount -o loop`) require a Linux host with `btrfs`/`xfs` kernel support and `CAP_SYS_ADMIN`, and have **not** been executed in this unprivileged container environment.

- **Commit tested**: `fb2e333646a698e292105b10302fd1a0b8cb34ab` (`main`, `git_commit` embedded as `fb2e333646a6`)
- **Reproduce**:
  ```bash
  ./scripts/build_release.sh --allow-dirty
  python3 -B bench/run_linux_e2e.py
  ```
- **Raw dataset**: [results_m3_linux.json](file:///Users/david/prj/Metafs/bench/results_m3_linux.json)
- **Script**: [run_linux_e2e.py](file:///Users/david/prj/Metafs/bench/run_linux_e2e.py) (stdlib-only Python 3.9+, extracts `metafs` directly from `dist/metafs-0.1.0-aarch64-linux-musl.tar.gz`)
- **Runtime**: Docker `27.5.1` (`linux/arm64`), `nginx:alpine` ephemeral `--rm` containers with `apk add --no-cache -q git python3 sqlite`
- **Container kernel / tools**: `Linux 6.18.58 #3 SMP Thu Nov 19 05:52:24 UTC 2026 aarch64 Linux`, `git version 2.54.1`, `2` CPUs, `MemTotal: 8018 MiB`, root FS `overlay`

## 1. Release Packaging (`scripts/build_release.sh --allow-dirty` on `fb2e333`)

All three targets built cleanly in `ReleaseSafe` with `-Dgit-commit=fb2e333646a6` and `COPYFILE_DISABLE=1`. Every tarball contains strictly: `metafs`, `LICENSE`, `README.md`, `CHANGELOG.md`, `DESIGN.md`, `docs/JSON_SCHEMA_V1.md` (zero `._*` AppleDouble entries). `shasum -a 256 -c dist/SHA256SUMS.txt` passed for all three archives.

> Final signed/published release digests will be generated from the clean tagged commit via `./scripts/build_release.sh --check-tag` at tag `v0.1.0`. The digests below correspond strictly to the current `dist/` build from `fb2e333`.

| Artifact | Size (bytes) | SHA-256 | `shasum -c` |
| --- | ---: | --- | :---: |
| `metafs-0.1.0-aarch64-macos.tar.gz` | `1,464,493` | `67941354c0ffb9a95ebd67e42e90c3b00b3654a49655c3b255e35aa3b78f5b24` | **OK** |
| `metafs-0.1.0-x86_64-linux-musl.tar.gz` | `4,898,586` | `85dc0ef9b068c85cc7d946a5da5b28120fb61fc1d436d7dba7a5fef3194805cc` | **OK** |
| `metafs-0.1.0-aarch64-linux-musl.tar.gz` | `4,882,972` | `de5471bb19eaa201e9a6fccd0c0f46485d280b9510863fa357a858a5ea711959` | **OK** |
| Extracted `aarch64-linux-musl` `metafs` binary | `15,709,184` | `6b65d3a846144e2b49d7e4a7bed6fb5410d0277abd8bc80ceb0209729eed61f2` | *(extracted & run)* |
| `SHA256SUMS.txt` | `309` | *(manifest)* | **OK** |

## 2. Linux Docker Matrix (`fb2e333` — `--init`: `12/12 PASS`, non-`--init`: `12/12 PASS`)

| Check | `--init` (`PID 1=init`) | non-`--init` (`PID 1=python3`) | Key Evidence (`fb2e333`) |
| --- | :---: | :---: | --- |
| `version_json` | **PASS** | **PASS** | `{"version":"0.1.0","git_commit":"fb2e333646a6","zig_version":"0.16.0","sqlite_version":"3.55.0"}` |
| `init_and_fs_probe` | **PASS** | **PASS** | `fs_type: "ext4_fallback"`, `cow_capability: "copy_fallback"`, warning `"copy_fallback active: filesystem does not support native block-level CoW"` |
| `create_and_backend` | **PASS** | **PASS** | `create`, `list`, and `status` all report `backend_used: "copy_fallback"`, warning `"copy_fallback used"` |
| `pool_init_checks` | **PASS** | **PASS** | Valid `--dry-run` exit `0` (`size_bytes: 536870912`, `parent_fs_type: "other"`, `parent_cow_capability: "copy_fallback"`, `dry_run: true`, `mounted: false`, zero image created); `--path /`, `--path /tmp/..`, symlink parent, and symlink mount path all exit `2` `INVALID_PATH`; non-empty dir under `0o700` parent w/ fake `mkfs.btrfs` stub exits `3` `POOL_DIR_NOT_EMPTY` (`mkfs_stub_called: false`, `non_empty_img_created: false`) |
| `pool_untrusted_parent` | **PASS** | **PASS** | `0o777` non-sticky parent dir exits `2` `UNTRUSTED_PARENT_DIR` (`mkfs_stub_called: false`, `img_created: false`) |
| `pool_private_staging_linkat` | **PASS** | **PASS** | `0o700` parent dir: fake `mkfs.btrfs` ran inside `.metafs-pool-stage-*` (`mode: "0o700"`, `argv[1:] == ["-f", "./image.img"]`), `linkat` published `pool.img` (`268,435,456` B), `leftover_stages: []`, `mount -o loop` exited `5` `MOUNT_PERMISSION_REQUIRED` |
| `linux_proc_meminfo_slot_sizing` | **PASS** | **PASS** | `MemAvail=668 MiB` (`--init`) / `642 MiB` (non-`--init`), `cpus=2` -> `got_jobs=1` |
| `full_lifecycle` | **PASS** | **PASS** | `init` -> `create` -> `diff` (`1`) -> `checkpoint` (`seq=1`) -> `fork` -> `rollback` (`hello-linux-v2`) -> `commit` (`refs/heads/metafs/linux-export`); `fork`, `status ws2`, and `list ws2` all report `copy_fallback` + warning `"copy_fallback used"` |
| `exec_barrier_and_exit_42` | **PASS** | **PASS** | `rc=42`, `barrier_txt="n_eace9702fc13d837\|1"` (`--init`) / `"n_70232f635aec330f\|1"` (non-`--init`) |
| `noslot_unpooled_exclusion` | **PASS** | **PASS** | `build_slot_leases` row `lease_mode='unpooled'`; live `rm --force` -> `rc=3 ACTIVE_BUILD_LEASE`, `rollback` -> `rc=3 ACTIVE_BUILD_LEASE` |
| `sigkill_pgid_survival_and_proc_stat` | **PASS** | **PASS** | `isLeaseRecordAlive` (`isHolderPidAlive` OR `isHolderPgidAlive`) + `getdents64` `/proc` scan + `diff_ms=0` both runs; live grandchild keeps `alive_zombie_found=0` and blocks `rm --force` (`rc=3`); after grandchild killed: `--init` (`leader_pid=107`, `leader_state_after="gone"`) and non-`--init` (`leader_pid=106`, `leader_state_after="Z"` confirmed via `/proc/106/stat`) both reclaim cleanly (`repaired_zombies=1, repaired_healthy=true`), subsequent `rm --force` returns `rc=0` |
| `doctor_orphan_and_single_gc` | **PASS** | **PASS** | `.work.tmp.orphan-check` removed (`orphan_temp_dirs_removed=1`); single `gc --purge-tombstones --purge-warm-cache --json` returns `purge_warm_cache: true`, `tombstones_purged: 2`, `warm_caches_purged: 0`, `checkpoints_deleted: 2`, `refs/metafs` empty (`""`) |

## 3. Unverified / Preview Limitations

- Native Linux `btrfs` / `xfs` `FICLONE` reflink cloning and `btrfs_subvol` capability paths have **not** been executed on a live `btrfs`/`xfs` filesystem.
- Real `metafs pool init` execution through `mkfs.btrfs` / `mkfs.xfs` and `mount -o loop` has **not** been executed in this unprivileged `nginx:alpine` container (no `btrfs-progs` / `xfsprogs` / `CAP_SYS_ADMIN`); path validation, parent trust, private `0o700` staging + `fchdir` + `linkat` publish + cleanup, symlink rejection, empty-dir enforcement prior to `mkfs`, and `--dry-run` preview are verified above, and macOS `POOL_LINUX_ONLY` is covered by E2E 25.
