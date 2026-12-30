#!/usr/bin/env python3
"""Native Linux btrfs/xfs FICLONE E2E, pool init, physical space, and 10k bench.

Runs against real loopback-mounted btrfs and/or xfs (reflink=1) images on a
Linux host with passwordless sudo (or as root). Stdlib-only Python 3.9+.

Usage:
    python3 -B bench/run_linux_reflink_e2e.py --bin zig-out/bin/metafs
    python3 -B bench/run_linux_reflink_e2e.py \
        --bin ./metafs-new --baseline-bin ./metafs-baseline \
        --fs btrfs,xfs --work-dir ./work --rounds 5 \
        --output ./results_linux_reflink.json
"""

import argparse
import concurrent.futures
import json
import os
import platform
import random
import re
import shutil
import signal
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time
from typing import Any, Dict, List, Optional, Sequence, Tuple

SUPPORTED_FS = ("btrfs", "xfs")
EXPECTED_FS_TYPE = {
    "btrfs": "btrfs",
    "xfs": "xfs_reflink",
}
GIT_ID_ENV = {
    "GIT_AUTHOR_NAME": "MetaFS Reflink E2E",
    "GIT_AUTHOR_EMAIL": "e2e@metafs.local",
    "GIT_COMMITTER_NAME": "MetaFS Reflink E2E",
    "GIT_COMMITTER_EMAIL": "e2e@metafs.local",
}


def build_augmented_path(base_path: Optional[str] = None) -> str:
    """Append /usr/sbin, /sbin, and ~/.cargo/bin without displacing PATH entries."""
    raw = os.environ.get("PATH", "") if base_path is None else base_path
    parts = [p for p in raw.split(os.pathsep) if p]
    extras = ["/usr/sbin", "/sbin"]
    cargo_bin = os.path.expanduser("~/.cargo/bin")
    if os.path.isdir(cargo_bin):
        extras.append(cargo_bin)
    for d in extras:
        if d not in parts:
            parts.append(d)
    return os.pathsep.join(parts)


def which_aug(name: str, aug_path: str) -> Optional[str]:
    return shutil.which(name, path=aug_path)


def make_env(aug_path: str, metafs_home: Optional[str] = None) -> Dict[str, str]:
    env = os.environ.copy()
    env["PATH"] = aug_path
    env.update(GIT_ID_ENV)
    if metafs_home is not None:
        env["METAFS_HOME"] = metafs_home
    return env


def priv_cmd(
    cmd: Sequence[str],
    env_overrides: Optional[Dict[str, str]] = None,
) -> List[str]:
    """Build command list using sudo -n env when not running as root."""
    if os.geteuid() == 0:
        return list(cmd)
    prefix = ["sudo", "-n"]
    if env_overrides:
        prefix.append("env")
        for k, v in env_overrides.items():
            prefix.append(f"{k}={v}")
    return prefix + list(cmd)


def run_cmd(
    cmd: Sequence[str],
    cwd: Optional[str] = None,
    env: Optional[Dict[str, str]] = None,
    check: bool = False,
) -> subprocess.CompletedProcess:
    proc = subprocess.run(
        list(cmd),
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if check and proc.returncode != 0:
        raise AssertionError(
            f"cmd failed rc={proc.returncode}: {cmd}\n"
            f"stdout={proc.stdout[-2000:]}\nstderr={proc.stderr[-2000:]}"
        )
    return proc


def run_priv(
    cmd: Sequence[str],
    aug_path: str,
    cwd: Optional[str] = None,
    env_overrides: Optional[Dict[str, str]] = None,
    check: bool = True,
) -> subprocess.CompletedProcess:
    env = make_env(aug_path)
    if env_overrides:
        env.update(env_overrides)
    full = priv_cmd(cmd, env_overrides=env_overrides)
    return run_cmd(full, cwd=cwd, env=env, check=check)


def run_json(
    cmd: Sequence[str],
    cwd: Optional[str] = None,
    env: Optional[Dict[str, str]] = None,
    expect_rc: int = 0,
) -> Tuple[subprocess.CompletedProcess, Dict[str, Any]]:
    proc = run_cmd(cmd, cwd=cwd, env=env, check=False)
    if proc.returncode != expect_rc:
        raise AssertionError(
            f"expected rc={expect_rc}, got {proc.returncode}: {cmd}\n"
            f"stdout={proc.stdout[-2000:]}\nstderr={proc.stderr[-2000:]}"
        )
    try:
        parsed = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise AssertionError(
            f"invalid JSON output from {cmd}: {exc}\n"
            f"stdout={proc.stdout[-2000:]}\nstderr={proc.stderr[-2000:]}"
        ) from exc
    return proc, parsed


def run_metafs_timed(
    bin_path: str,
    home: str,
    repo: str,
    args: Sequence[str],
    aug_path: str,
    expect_rc: Optional[int] = 0,
) -> Tuple[float, subprocess.CompletedProcess, Optional[Dict[str, Any]]]:
    env = make_env(aug_path, metafs_home=home)
    cmd = [bin_path] + list(args)
    t0 = time.perf_counter()
    proc = run_cmd(cmd, cwd=repo, env=env, check=False)
    wall_ms = (time.perf_counter() - t0) * 1000.0
    if expect_rc is not None and proc.returncode != expect_rc:
        raise AssertionError(
            f"expected rc={expect_rc}, got {proc.returncode}: {cmd}\n"
            f"stdout={proc.stdout[-2000:]}\nstderr={proc.stderr[-2000:]}"
        )
    parsed: Optional[Dict[str, Any]] = None
    if "--json" in args and proc.stdout.strip():
        try:
            parsed = json.loads(proc.stdout)
        except json.JSONDecodeError:
            parsed = None
        if isinstance(parsed, dict) and parsed.get("schema_version") != 2:
            raise AssertionError(
                f"expected schema_version=2 from {cmd}, got {parsed.get('schema_version')!r}: {parsed}"
            )
    return wall_ms, proc, parsed


def percentile(values: Sequence[float], p: float) -> float:
    """Linear-interpolation percentile matching numpy default."""
    if not values:
        return 0.0
    xs = sorted(values)
    if len(xs) == 1:
        return float(xs[0])
    k = (len(xs) - 1) * (p / 100.0)
    f = int(k)
    c = min(f + 1, len(xs) - 1)
    if f == c:
        return float(xs[f])
    return float(xs[f] + (xs[c] - xs[f]) * (k - f))


def summarize_ms(values_ms: Sequence[float]) -> Dict[str, Any]:
    if not values_ms:
        return {"n": 0, "samples_ms": []}
    return {
        "n": len(values_ms),
        "min_ms": round(min(values_ms), 3),
        "median_ms": round(statistics.median(values_ms), 3),
        "p95_ms": round(percentile(values_ms, 95.0), 3),
        "max_ms": round(max(values_ms), 3),
        "mean_ms": round(statistics.fmean(values_ms), 3),
        "samples_ms": [round(v, 3) for v in values_ms],
    }


def _decode_mount_field(raw: str) -> str:
    return raw.replace("\\040", " ").replace("\\011", "\t").replace("\\012", "\n").replace("\\134", "\\")


def is_mounted(path: str) -> bool:
    target = os.path.normpath(os.path.realpath(path)) if os.path.exists(path) else os.path.normpath(path)
    raw_target = os.path.normpath(path)
    try:
        with open("/proc/mounts", "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 2:
                    mp = os.path.normpath(_decode_mount_field(parts[1]))
                    if mp == target or mp == raw_target:
                        return True
    except OSError:
        return False
    return False


class MountRegistry:
    """Tracks loopback mounts and directories for deterministic LIFO cleanup."""

    def __init__(self, aug_path: str) -> None:
        self.aug_path = aug_path
        self.entries: List[Dict[str, Any]] = []
        self.warnings: List[str] = []

    def register(
        self,
        mount_point: str,
        image_path: Optional[str] = None,
        cleanup_dir: Optional[str] = None,
        use_priv_rm: bool = False,
    ) -> Dict[str, Any]:
        entry = {
            "mount_point": os.path.abspath(mount_point),
            "image_path": os.path.abspath(image_path) if image_path else None,
            "cleanup_dir": os.path.abspath(cleanup_dir) if cleanup_dir else None,
            "use_priv_rm": use_priv_rm,
            "cleaned": False,
        }
        self.entries.append(entry)
        return entry

    def _remove_path(self, path: str, use_priv_rm: bool) -> None:
        if not os.path.lexists(path):
            return
        if use_priv_rm:
            res = run_priv(["rm", "-rf", path], self.aug_path, check=False)
            if res.returncode != 0:
                self.warnings.append(f"failed sudo rm -rf {path}: rc={res.returncode} {res.stderr.strip()}")
            return
        try:
            if os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path)
            else:
                os.unlink(path)
        except PermissionError:
            res = run_priv(["rm", "-rf", path], self.aug_path, check=False)
            if res.returncode != 0:
                self.warnings.append(f"failed fallback sudo rm -rf {path}: rc={res.returncode} {res.stderr.strip()}")
        except OSError as exc:
            self.warnings.append(f"failed removing {path}: {exc}")

    def cleanup_entry(self, entry: Dict[str, Any]) -> None:
        if entry["cleaned"]:
            return
        mnt = entry["mount_point"]
        unmounted = True
        if is_mounted(mnt):
            unmounted = False
            os.sync()
            for attempt in range(3):
                res = run_priv(["umount", mnt], self.aug_path, check=False)
                if res.returncode == 0 or not is_mounted(mnt):
                    unmounted = True
                    break
                time.sleep(0.5)
                os.sync()
            if not unmounted:
                warn_msg = f"normal umount busy for {mnt}; retrying with umount -l"
                self.warnings.append(warn_msg)
                print(f"[warn] {warn_msg}", file=sys.stderr, flush=True)
                res_lazy = run_priv(["umount", "-l", mnt], self.aug_path, check=False)
                time.sleep(0.3)
                if res_lazy.returncode == 0 and not is_mounted(mnt):
                    unmounted = True
                else:
                    err_msg = f"CRITICAL: failed to unmount {mnt}: rc={res_lazy.returncode} {res_lazy.stderr.strip()}"
                    self.warnings.append(err_msg)
                    print(f"[warn] {err_msg}", file=sys.stderr, flush=True)
        if not unmounted:
            # Never remove a directory or image backing an active mount.
            entry["cleaned"] = True
            return
        if entry["image_path"]:
            self._remove_path(entry["image_path"], entry["use_priv_rm"])
        if entry["cleanup_dir"]:
            self._remove_path(entry["cleanup_dir"], entry["use_priv_rm"])
        else:
            self._remove_path(mnt, entry["use_priv_rm"])
        entry["cleaned"] = True

    def cleanup_all(self) -> None:
        for entry in reversed(self.entries):
            self.cleanup_entry(entry)


def safe_rmtree(path: str, aug_path: str) -> None:
    if not os.path.lexists(path):
        return
    try:
        shutil.rmtree(path)
    except PermissionError:
        run_priv(["rm", "-rf", path], aug_path, check=False)


def fs_used_bytes(mount_point: str) -> Dict[str, int]:
    """Read physical used/available bytes via statvfs after syncing."""
    os.sync()
    time.sleep(0.2)
    os.sync()
    sv = os.statvfs(mount_point)
    return {
        "used_bytes": int((sv.f_blocks - sv.f_bfree) * sv.f_frsize),
        "avail_bytes": int(sv.f_bavail * sv.f_frsize),
        "total_bytes": int(sv.f_blocks * sv.f_frsize),
        "frsize": int(sv.f_frsize),
    }


def dir_du_bytes(path: str, apparent: bool = False) -> int:
    """Return du bytes for path (apparent via -sb, or allocated via -B1 -s)."""
    cmd = ["du", "-sb", path] if apparent else ["du", "-B1", "-s", path]
    proc = run_cmd(cmd, check=False)
    if proc.returncode != 0 or not proc.stdout.strip():
        return -1
    return int(proc.stdout.split()[0])


def dir_logical_bytes(path: str, exclude_top: Optional[set] = None) -> Tuple[int, int]:
    """Return (file_count, logical_bytes) walking path without following symlinks."""
    count = 0
    logical = 0
    excl = exclude_top or set()
    root_abs = os.path.abspath(path)
    stack = [root_abs]
    while stack:
        cur = stack.pop()
        is_top = cur == root_abs
        with os.scandir(cur) as it:
            for entry in it:
                if is_top and entry.name in excl:
                    continue
                if entry.is_dir(follow_symlinks=False):
                    stack.append(entry.path)
                else:
                    count += 1
                    logical += entry.stat(follow_symlinks=False).st_size
    return count, logical


def git_state(repo_dir: str, aug_path: str) -> Dict[str, Any]:
    env = make_env(aug_path)
    head = run_cmd(["git", "rev-parse", "HEAD"], cwd=repo_dir, env=env, check=True).stdout.strip()
    status_short = run_cmd(["git", "status", "--porcelain"], cwd=repo_dir, env=env, check=True).stdout.strip()
    refs_raw = run_cmd(["git", "for-each-ref", "refs/metafs"], cwd=repo_dir, env=env, check=True).stdout.strip()
    refs = [ln for ln in refs_raw.splitlines() if ln.strip()]
    return {"head": head, "status_short": status_short, "refs_metafs": refs}


def git_init_and_commit(repo_dir: str, message: str, aug_path: str) -> str:
    env = make_env(aug_path)
    run_cmd(["git", "init", "-b", "main"], cwd=repo_dir, env=env, check=True)
    run_cmd(["git", "add", "."], cwd=repo_dir, env=env, check=True)
    run_cmd(["git", "commit", "-q", "-m", message], cwd=repo_dir, env=env, check=True)
    return run_cmd(["git", "rev-parse", "HEAD"], cwd=repo_dir, env=env, check=True).stdout.strip()


def rm_all_and_gc(
    bin_path: str,
    home: str,
    repo: str,
    names: Sequence[str],
    aug_path: str,
) -> Dict[str, Any]:
    rm_results = []
    for name in names:
        _, proc, j = run_metafs_timed(
            bin_path, home, repo, ["rm", name, "--discard-unexported", "--json"], aug_path, expect_rc=0
        )
        assert j is not None and j.get("data", {}).get("state") == "absent", j
        rm_results.append({"name": name, "rc": proc.returncode, "ok": bool(j and j.get("ok"))})
    refs_before_gc = git_state(repo, aug_path)["refs_metafs"]
    _, _, gc_j = run_metafs_timed(
        bin_path, home, repo, ["sys", "gc", "--json"], aug_path, expect_rc=0
    )
    refs_after = git_state(repo, aug_path)["refs_metafs"]
    return {
        "rm_count": len(rm_results),
        "all_rm_ok": all(r["ok"] for r in rm_results),
        "refs_before_gc": refs_before_gc,
        "refs_clean_immediately_after_rm": len(refs_before_gc) == 0,
        "gc": gc_j["data"] if gc_j else None,
        "refs_metafs_after": refs_after,
        "refs_clean": len(refs_after) == 0,
    }


def read_proc_stat(pid: int) -> Tuple[str, int, int]:
    with open(f"/proc/{pid}/stat", "r", encoding="utf-8") as f:
        raw = f.read()
    rparen = raw.rfind(")")
    rest = raw[rparen + 2 :].split()
    return rest[0], int(rest[2]), int(rest[19])


def read_btime() -> int:
    with open("/proc/stat", "r", encoding="utf-8") as f:
        for line in f:
            if line.startswith("btime "):
                return int(line.split()[1])
    raise RuntimeError("btime not found in /proc/stat")


def read_text(path: str) -> str:
    with open(path, "r", encoding="utf-8") as f:
        return f.read()


def write_text(path: str, content: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(content)


def mount_loop_fs(
    fs_name: str,
    fs_dir: str,
    size: str,
    aug_path: str,
    registry: MountRegistry,
) -> Tuple[str, str]:
    """Create sparse image, format btrfs or xfs (reflink=1), mount -o loop, chown."""
    os.makedirs(fs_dir, exist_ok=True)
    img_path = os.path.join(fs_dir, f"{fs_name}.img")
    mnt_path = os.path.join(fs_dir, "mnt")
    os.makedirs(mnt_path, exist_ok=True)
    registry.register(mnt_path, image_path=img_path, cleanup_dir=fs_dir, use_priv_rm=False)

    run_cmd(["truncate", "-s", size, img_path], env=make_env(aug_path), check=True)
    if fs_name == "btrfs":
        mkfs_exe = which_aug("mkfs.btrfs", aug_path)
        if not mkfs_exe:
            raise RuntimeError("mkfs.btrfs not found in augmented PATH")
        run_priv([mkfs_exe, "-f", img_path], aug_path, check=True)
    elif fs_name == "xfs":
        mkfs_exe = which_aug("mkfs.xfs", aug_path)
        if not mkfs_exe:
            raise RuntimeError("mkfs.xfs not found in augmented PATH")
        run_priv([mkfs_exe, "-m", "reflink=1", "-f", img_path], aug_path, check=True)
    else:
        raise ValueError(f"unsupported fs: {fs_name}")

    run_priv(["mount", "-o", "loop", img_path, mnt_path], aug_path, check=True)
    uid = os.getuid()
    gid = os.getgid()
    run_priv(["chown", f"{uid}:{gid}", mnt_path], aug_path, check=True)
    return img_path, mnt_path


# ---------------------------------------------------------------------------
# Test 1: Full Native FICLONE Lifecycle
# ---------------------------------------------------------------------------

def test_1_full_lifecycle(
    bin_path: str,
    fs_name: str,
    mnt: str,
    aug_path: str,
) -> Dict[str, Any]:
    t_dir = os.path.join(mnt, "t1_lifecycle")
    repo = os.path.join(t_dir, "repo")
    home = os.path.join(t_dir, "home")
    ws_root = os.path.join(t_dir, "nodes")
    os.makedirs(repo)
    os.makedirs(home)
    try:
        write_text(os.path.join(repo, "hello.txt"), "hello-v1\n")
        write_text(os.path.join(repo, "src", "app.txt"), "app-v1\n")
        write_text(os.path.join(repo, "README.md"), "# FICLONE lifecycle\n")
        write_text(os.path.join(repo, ".gitignore"), "build/\n.env.local\n")
        seed_val = "SEED_TOKEN=reflink-ok\n"
        write_text(os.path.join(repo, ".env.local"), seed_val)
        os.makedirs(os.path.join(repo, "build"))
        with open(os.path.join(repo, "build", "ephemeral.o"), "wb") as f:
            f.write(b"\x7fEPH" * 256)

        git_init_and_commit(repo, "initial lifecycle repo", aug_path)
        pre_git = git_state(repo, aug_path)
        pre_hello = read_text(os.path.join(repo, "hello.txt"))

        _, _, init_j = run_metafs_timed(
            bin_path, home, repo, ["sys", "init", "--ws-root", ws_root, "--exclude", "build", "--json"], aug_path, expect_rc=0
        )
        expected_fs = EXPECTED_FS_TYPE[fs_name]
        assert init_j is not None
        assert init_j["ok"] is True
        assert init_j["data"]["cow_capability"] == "ficlone", init_j
        assert init_j["data"]["fs_type"] == expected_fs, init_j

        # create ws1
        _, _, cr_j = run_metafs_timed(
            bin_path, home, repo, ["create", "ws1", "--json"], aug_path, expect_rc=0
        )
        assert cr_j is not None and cr_j["ok"] is True
        assert cr_j["data"]["backend_used"] == "ficlone", cr_j
        assert cr_j["data"]["origin_kind"] == "host", cr_j
        ws1_work = cr_j["data"]["work_path"]
        assert read_text(os.path.join(ws1_work, ".env.local")) == seed_val
        assert not os.path.exists(os.path.join(ws1_work, "build", "ephemeral.o"))

        # edit + diff + snap ws1
        write_text(os.path.join(ws1_work, "hello.txt"), "hello-ws1-v2\n")
        _, _, diff1_j = run_metafs_timed(
            bin_path, home, repo, ["diff", "ws1@base..ws1", "--stat", "--json"], aug_path, expect_rc=0
        )
        assert diff1_j is not None and diff1_j["data"]["files_changed"] == 1, diff1_j
        _, _, ck1_j = run_metafs_timed(
            bin_path, home, repo, ["snap", "ws1", "-m", "c1", "--json"], aug_path, expect_rc=0
        )
        assert ck1_j is not None and ck1_j["data"]["seq"] == 1, ck1_j

        # 3-level chain: ws1 -> ws2 -> ws3
        _, _, fk2_j = run_metafs_timed(
            bin_path, home, repo, ["create", "ws2", "--from", "ws1", "--json"], aug_path, expect_rc=0
        )
        assert fk2_j is not None and fk2_j["ok"] is True
        assert fk2_j["data"]["origin_source_name"] == "ws1", fk2_j
        assert fk2_j["data"]["backend_used"] == "ficlone", fk2_j
        ws2_work = fk2_j["data"]["work_path"]

        write_text(os.path.join(ws2_work, "hello.txt"), "hello-ws2-c2\n")
        _, _, ck2_j = run_metafs_timed(
            bin_path, home, repo, ["snap", "ws2", "-m", "c2", "--json"], aug_path, expect_rc=0
        )
        assert ck2_j is not None and ck2_j["data"]["seq"] == 1, ck2_j

        _, _, fk3_j = run_metafs_timed(
            bin_path, home, repo, ["create", "ws3", "--from", "ws2", "--json"], aug_path, expect_rc=0
        )
        assert fk3_j is not None and fk3_j["ok"] is True
        assert fk3_j["data"]["origin_source_name"] == "ws2", fk3_j
        assert fk3_j["data"]["backend_used"] == "ficlone", fk3_j
        ws3_work = fk3_j["data"]["work_path"]

        # Pin ws2@ckpt-1 before deleting ws2 (v2 tombstone-free retention)
        _, _, pin_j = run_metafs_timed(
            bin_path, home, repo, ["pin", "ws2@ckpt-1", "keep-ws2-c1", "--json"], aug_path, expect_rc=0
        )
        assert pin_j is not None and pin_j["op_id"] is None, pin_j

        # O(1) delete middle parent ws2 -> absent (no tombstone placeholder) while ws3 stays ready
        _, _, rm2_j = run_metafs_timed(
            bin_path, home, repo, ["rm", "ws2", "--discard-unexported", "--json"], aug_path, expect_rc=0
        )
        assert rm2_j is not None and rm2_j["data"]["state"] == "absent", rm2_j

        _, _, ls_j = run_metafs_timed(
            bin_path, home, repo, ["ls", "--deleted", "--json"], aug_path, expect_rc=0
        )
        assert ls_j is not None
        active_by_name = {n["name"]: n for n in ls_j["data"]["workspaces"]}
        deleted_by_name = {n["name"]: n for n in ls_j["data"]["deleted_workspaces"]}
        assert "ws2" not in active_by_name and "ws2" in deleted_by_name, ls_j
        assert active_by_name.get("ws3") is not None and active_by_name["ws3"]["state"] == "ready", ls_j

        # ws3 remains readable & writable
        assert read_text(os.path.join(ws3_work, "hello.txt")) == "hello-ws2-c2\n"
        write_text(os.path.join(ws3_work, "hello.txt"), "hello-ws3-edit\n")
        _, _, diff3_j = run_metafs_timed(
            bin_path, home, repo, ["diff", "ws3@base..ws3", "--stat", "--json"], aug_path, expect_rc=0
        )
        assert diff3_j is not None and diff3_j["ok"] is True and diff3_j["data"]["files_changed"] == 1, diff3_j

        # v2 zero silent fallback: deleted ws2@ckpt-1 fails; pin: without --seeds fails exit 2
        _, _, _ = run_metafs_timed(
            bin_path, home, repo, ["create", "ws4-bad", "--from", "ws2@ckpt-1", "--json"], aug_path, expect_rc=3
        )
        _, _, noseed_j = run_metafs_timed(
            bin_path, home, repo, ["create", "ws4-noseeds", "--from", "pin:keep-ws2-c1", "--json"], aug_path, expect_rc=2
        )
        assert noseed_j is not None and noseed_j["error"]["code"] == "SEEDS_FLAG_REQUIRED", noseed_j

        # Explicit create from pin:keep-ws2-c1 with --seeds ws1
        _, _, fk4_j = run_metafs_timed(
            bin_path, home, repo, ["create", "ws4", "--from", "pin:keep-ws2-c1", "--seeds", "ws1", "--json"], aug_path, expect_rc=0
        )
        assert fk4_j is not None and fk4_j["ok"] is True, fk4_j
        assert fk4_j["data"]["backend_used"] == "ficlone", fk4_j
        seed_source = fk4_j["data"]["seed_source"]
        ws4_work = fk4_j["data"]["work_path"]
        assert read_text(os.path.join(ws4_work, ".env.local")) == seed_val
        assert read_text(os.path.join(ws4_work, "hello.txt")) == "hello-ws2-c2\n"

        # Restore ws1 to ws1@base --discard-changes: tracked reverted, seed preserved
        _, _, rb_j = run_metafs_timed(
            bin_path, home, repo, ["restore", "ws1", "ws1@base", "--discard-changes", "--json"], aug_path, expect_rc=0
        )
        assert rb_j is not None and rb_j["ok"] is True, rb_j
        assert read_text(os.path.join(ws1_work, "hello.txt")) == "hello-v1\n"
        assert read_text(os.path.join(ws1_work, ".env.local")) == seed_val

        # Export ws1 to branch and verify host repo is untouched
        _, _, com_j = run_metafs_timed(
            bin_path,
            home,
            repo,
            ["export", "ws1", "--branch", "metafs/linux-reflink", "-m", "export", "--json"],
            aug_path,
            expect_rc=0,
        )
        assert com_j is not None and com_j["ok"] is True, com_j
        env = make_env(aug_path)
        exported_hello = run_cmd(
            ["git", "show", "refs/heads/metafs/linux-reflink:hello.txt"], cwd=repo, env=env, check=True
        ).stdout
        exported_app = run_cmd(
            ["git", "show", "refs/heads/metafs/linux-reflink:src/app.txt"], cwd=repo, env=env, check=True
        ).stdout
        assert exported_hello == "hello-v1\n", exported_hello
        assert exported_app == "app-v1\n", exported_app
        env_ls = run_cmd(
            ["git", "ls-tree", "-r", "--name-only", "refs/heads/metafs/linux-reflink"],
            cwd=repo,
            env=env,
            check=True,
        ).stdout.splitlines()
        assert ".env.local" not in env_ls, env_ls

        post_git = git_state(repo, aug_path)
        assert post_git["head"] == pre_git["head"], (pre_git, post_git)
        assert post_git["status_short"] == "", post_git
        assert read_text(os.path.join(repo, "hello.txt")) == pre_hello

        run_metafs_timed(bin_path, home, repo, ["unpin", "keep-ws2-c1", "--json"], aug_path, expect_rc=0)
        cleanup = rm_all_and_gc(bin_path, home, repo, ["ws1", "ws3", "ws4"], aug_path)
        assert cleanup["all_rm_ok"] and cleanup["refs_clean"], cleanup

        return {
            "pass": True,
            "fs_type": init_j["data"]["fs_type"],
            "cow_capability": init_j["data"]["cow_capability"],
            "ws1_create_backend": cr_j["data"]["backend_used"],
            "ws2_state_after_rm": rm2_j["data"]["state"],
            "ws4_seed_source": seed_source,
            "ws4_backend": fk4_j["data"]["backend_used"],
            "host_head_unchanged": post_git["head"] == pre_git["head"],
            "host_status_clean": post_git["status_short"] == "",
            "cleanup": cleanup,
        }
    finally:
        safe_rmtree(t_dir, aug_path)


# ---------------------------------------------------------------------------
# Test 2: Real `metafs pool init` End-to-End (host ext4 -> loopback pool)
# ---------------------------------------------------------------------------

def test_2_pool_init_e2e(
    bin_path: str,
    fs_name: str,
    host_run_dir: str,
    aug_path: str,
    registry: MountRegistry,
) -> Dict[str, Any]:
    t_dir = os.path.join(host_run_dir, f"t2_pool_{fs_name}")
    host_repo = os.path.join(t_dir, "host_repo")
    metafs_home = os.path.join(t_dir, "metafs_home")
    pool_home = os.path.join(t_dir, "pool_home")
    os.makedirs(host_repo)
    os.makedirs(metafs_home)
    os.makedirs(pool_home)

    # pool.zig validateDirTrust checks EVERY ancestor up to '/'; under euid=0
    # every ancestor must be root-owned (or sticky if group/world writable).
    # /tmp is root-owned 1777, whereas --work-dir under ~/ is user-owned.
    nonce = f"{os.getpid()}_{int(time.time() * 1000)}"
    pool_parent = f"/tmp/metafs_pool_e2e_{fs_name}_{nonce}"
    pool_dir = os.path.join(pool_parent, "pool")
    pool_img = pool_dir + ".img"
    pool_entry = registry.register(
        pool_dir,
        image_path=pool_img,
        cleanup_dir=pool_parent,
        use_priv_rm=True,
    )

    try:
        write_text(os.path.join(host_repo, "hello.txt"), "host-ext4-v1\n")
        write_text(os.path.join(host_repo, ".gitignore"), "build/\n.env.local\n")
        write_text(os.path.join(host_repo, ".env.local"), "POOL_SEED=1\n")
        git_init_and_commit(host_repo, "pool e2e host repo", aug_path)
        pre_git = git_state(host_repo, aug_path)

        run_priv(["mkdir", "-p", "-m", "0700", pool_parent], aug_path, check=True)
        run_priv(["chmod", "0700", pool_parent], aug_path, check=True)

        p_init = run_priv(
            [
                bin_path,
                "sys",
                "pool",
                "init",
                "--size",
                "1G",
                "--fs",
                fs_name,
                "--path",
                pool_dir,
                "--json",
            ],
            aug_path,
            env_overrides={"PATH": aug_path, "METAFS_HOME": pool_home},
            check=False,
        )
        if p_init.returncode != 0:
            raise AssertionError(
                f"pool init failed rc={p_init.returncode}\n"
                f"stdout={p_init.stdout[-2000:]}\nstderr={p_init.stderr[-2000:]}"
            )
        pool_j = json.loads(p_init.stdout)
        assert pool_j["ok"] is True, pool_j
        assert pool_j["data"]["mounted"] is True, pool_j
        assert pool_j["data"]["fs_type"] == fs_name, pool_j
        cmds = pool_j["data"].get("commands", [])
        if fs_name == "xfs":
            assert any("-m reflink=1" in c for c in cmds), f"missing -m reflink=1 in {cmds}"

        uid = os.getuid()
        gid = os.getgid()
        run_priv(["chown", f"{uid}:{gid}", pool_dir], aug_path, check=True)
        run_priv(["chmod", "0755", pool_parent], aug_path, check=True)

        host_dev = os.stat(host_repo).st_dev
        pool_dev = os.stat(pool_dir).st_dev
        assert host_dev != pool_dev, f"expected distinct st_dev, both {host_dev}"

        pool_nodes = os.path.join(pool_dir, "nodes")

        # sys init without --allow-cross-fs-copy -> rc=5 EXDEV_CROSS_FS
        _, _, init_exdev = run_metafs_timed(
            bin_path,
            metafs_home,
            host_repo,
            ["sys", "init", "--ws-root", pool_nodes, "--json"],
            aug_path,
            expect_rc=5,
        )
        assert init_exdev is not None and init_exdev["error"]["code"] == "EXDEV_CROSS_FS", init_exdev

        # sys init with --allow-cross-fs-copy -> ok
        _, _, init_ok = run_metafs_timed(
            bin_path,
            metafs_home,
            host_repo,
            ["sys", "init", "--ws-root", pool_nodes, "--allow-cross-fs-copy", "--json"],
            aug_path,
            expect_rc=0,
        )
        assert init_ok is not None and init_ok["ok"] is True, init_ok

        # create without --allow-cross-fs-copy -> rc=5 EXDEV_CROSS_FS
        _, _, cr_exdev = run_metafs_timed(
            bin_path,
            metafs_home,
            host_repo,
            ["create", "ws-in", "--json"],
            aug_path,
            expect_rc=5,
        )
        assert cr_exdev is not None and cr_exdev["error"]["code"] == "EXDEV_CROSS_FS", cr_exdev

        # create with --allow-cross-fs-copy -> copy_fallback ingest
        _, _, cr_in = run_metafs_timed(
            bin_path,
            metafs_home,
            host_repo,
            ["create", "ws-in", "--allow-cross-fs-copy", "--json"],
            aug_path,
            expect_rc=0,
        )
        assert cr_in is not None and cr_in["ok"] is True, cr_in
        assert cr_in["data"]["backend_used"] == "copy_fallback", cr_in

        # create child from ws-in inside pool -> ficlone!
        _, _, fk_pool = run_metafs_timed(
            bin_path,
            metafs_home,
            host_repo,
            ["create", "ws-fork", "--from", "ws-in", "--json"],
            aug_path,
            expect_rc=0,
        )
        assert fk_pool is not None and fk_pool["ok"] is True, fk_pool
        assert fk_pool["data"]["backend_used"] == "ficlone", fk_pool

        cleanup = rm_all_and_gc(bin_path, metafs_home, host_repo, ["ws-in", "ws-fork"], aug_path)
        assert cleanup["all_rm_ok"] and cleanup["refs_clean"], cleanup
        post_git = git_state(host_repo, aug_path)
        assert post_git["head"] == pre_git["head"] and post_git["status_short"] == ""

        return {
            "pass": True,
            "pool_dir": pool_dir,
            "pool_fs_type": pool_j["data"]["fs_type"],
            "pool_commands": cmds,
            "host_dev": host_dev,
            "pool_dev": pool_dev,
            "init_exdev_code": init_exdev["error"]["code"],
            "create_exdev_code": cr_exdev["error"]["code"],
            "ingest_backend": cr_in["data"]["backend_used"],
            "in_pool_fork_backend": fk_pool["data"]["backend_used"],
            "cleanup": cleanup,
        }
    finally:
        registry.cleanup_entry(pool_entry)
        safe_rmtree(t_dir, aug_path)


# ---------------------------------------------------------------------------
# Test 3: True Physical Block-Sharing Verification (statvfs, NOT du)
# ---------------------------------------------------------------------------

def test_3_physical_block_sharing(
    bin_path: str,
    fs_name: str,
    mnt: str,
    host_run_dir: str,
    aug_path: str,
) -> Dict[str, Any]:
    t_dir = os.path.join(mnt, "t3_space")
    repo = os.path.join(t_dir, "repo")
    ws_root = os.path.join(t_dir, "nodes")
    home = os.path.join(host_run_dir, f"t3_home_{fs_name}")
    os.makedirs(repo)
    os.makedirs(home)
    try:
        n_files = 40
        file_bytes = 1024 * 1024
        for i in range(n_files):
            with open(os.path.join(repo, f"blob_{i:02d}.bin"), "wb") as f:
                f.write(os.urandom(file_bytes))
        single_logical_bytes = n_files * file_bytes
        git_init_and_commit(repo, "40x1MiB random payload", aug_path)

        run_metafs_timed(
            bin_path, home, repo, ["sys", "init", "--ws-root", ws_root, "--json"], aug_path, expect_rc=0
        )
        before = fs_used_bytes(mnt)

        ws_names = [f"ws-p{i}" for i in range(5)]
        work_paths = []
        backends = []
        for name in ws_names:
            _, _, cr_j = run_metafs_timed(
                bin_path, home, repo, ["create", name, "--json"], aug_path, expect_rc=0
            )
            assert cr_j is not None and cr_j["ok"] is True, cr_j
            assert cr_j["data"]["backend_used"] == "ficlone", cr_j
            work_paths.append(cr_j["data"]["work_path"])
            backends.append(cr_j["data"]["backend_used"])

        after = fs_used_bytes(mnt)
        delta_bytes = after["used_bytes"] - before["used_bytes"]
        ratio = delta_bytes / float(single_logical_bytes)

        du_sb_sum = sum(dir_du_bytes(wp, apparent=True) for wp in work_paths)
        du_alloc_sum = sum(dir_du_bytes(wp, apparent=False) for wp in work_paths)

        btrfs_df_out = None
        btrfs_exe = which_aug("btrfs", aug_path) if fs_name == "btrfs" else None
        if btrfs_exe:
            p_bdf = run_cmd([btrfs_exe, "filesystem", "df", mnt], env=make_env(aug_path), check=False)
            btrfs_df_out = p_bdf.stdout.strip() if p_bdf.returncode == 0 else p_bdf.stderr.strip()

        filefrag_sample = None
        filefrag_exe = which_aug("filefrag", aug_path)
        if filefrag_exe and work_paths:
            sample_file = os.path.join(work_paths[0], "blob_00.bin")
            p_ff = run_cmd([filefrag_exe, "-v", sample_file], env=make_env(aug_path), check=False)
            raw_ff = (p_ff.stdout or p_ff.stderr).strip().splitlines()
            filefrag_sample = "\n".join(raw_ff[:40])

        assert delta_bytes < single_logical_bytes, (
            f"physical delta {delta_bytes} >= single logical {single_logical_bytes} "
            f"(ratio={ratio:.3f}, fs={fs_name})"
        )

        cleanup = rm_all_and_gc(bin_path, home, repo, ws_names, aug_path)
        assert cleanup["all_rm_ok"] and cleanup["refs_clean"], cleanup

        return {
            "pass": True,
            "workspace_count": len(ws_names),
            "single_logical_bytes": single_logical_bytes,
            "total_logical_5x_bytes": single_logical_bytes * len(ws_names),
            "backends": backends,
            "statvfs_before": before,
            "statvfs_after": after,
            "physical_delta_bytes": delta_bytes,
            "physical_ratio_vs_single_logical": round(ratio, 4),
            "du_sb_sum_bytes": du_sb_sum,
            "du_alloc_sum_bytes": du_alloc_sum,
            "du_caveat": "du sums per-directory apparent/block counts and overcounts shared FICLONE extents; physical delta uses statvfs after sync.",
            "btrfs_filesystem_df": btrfs_df_out,
            "filefrag_sample": filefrag_sample,
            "cleanup": cleanup,
        }
    finally:
        safe_rmtree(t_dir, aug_path)
        safe_rmtree(home, aug_path)
        os.sync()


# ---------------------------------------------------------------------------
# Test 4: Anti-Stale Binary Regression
# ---------------------------------------------------------------------------

def _set_tree_mtime(root: str, ts: float) -> int:
    count = 0
    for dp, _, files in os.walk(root):
        for fn in files:
            p = os.path.join(dp, fn)
            try:
                os.utime(p, (ts, ts), follow_symlinks=False)
                count += 1
            except (FileNotFoundError, NotImplementedError):
                pass
    return count


def _max_mtime_in_dirs(dirs: Sequence[str]) -> float:
    best = 0.0
    for root in dirs:
        if not os.path.isdir(root):
            continue
        for dp, _, files in os.walk(root):
            for fn in files:
                try:
                    mt = os.stat(os.path.join(dp, fn), follow_symlinks=False).st_mtime
                except FileNotFoundError:
                    continue
                if mt > best:
                    best = mt
    return best


def detect_toolchains(aug_path: str) -> Dict[str, Any]:
    cxx = None
    if which_aug("cmake", aug_path) and which_aug("ninja", aug_path):
        for cand in ("g++", "clang++", "c++"):
            found = which_aug(cand, aug_path)
            if found:
                cxx = found
                break
    rust_ok = bool(which_aug("cargo", aug_path) and which_aug("rustc", aug_path))
    zig_ok = False
    zig_ver = None
    zig_exe = which_aug("zig", aug_path)
    if zig_exe:
        p = run_cmd([zig_exe, "version"], env=make_env(aug_path), check=False)
        zig_ver = p.stdout.strip()
        zig_ok = p.returncode == 0 and zig_ver == "0.16.0"
    return {
        "cpp": cxx,
        "rust": rust_ok,
        "zig": zig_ok,
        "zig_version": zig_ver,
    }


def _run_anti_stale_lang(
    bin_path: str,
    home: str,
    repo: str,
    ws_root: str,
    adapter: str,
    build_cmd: str,
    main_rel: str,
    other_src_rel: str,
    artifact_dirs: Sequence[str],
    v1_out: str,
    v2_src: str,
    v2_out: str,
    v2_fut_src: str,
    v2_fut_out: str,
    aug_path: str,
) -> Dict[str, Any]:
    run_metafs_timed(
        bin_path,
        home,
        repo,
        ["sys", "init", "--ws-root", ws_root, *[arg for d in artifact_dirs for arg in ("--exclude", d)], "--json"],
        aug_path,
        expect_rc=0,
    )
    cases: Dict[str, Any] = {}
    ws_names = [f"ws-{adapter}-eq", f"ws-{adapter}-fut"]

    def _build(ws: str) -> Dict[str, Any]:
        wms, proc, _ = run_metafs_timed(
            bin_path, home, repo, ["exec", ws, "--", "sh", "-c", build_cmd], aug_path, expect_rc=None
        )
        return {
            "rc": proc.returncode,
            "wall_ms": round(wms, 2),
            "stdout": proc.stdout.strip(),
            "stderr_tail": proc.stderr[-400:].strip() if proc.returncode != 0 else "",
        }

    # Case 1: equal_timestamp
    _, _, cr_eq = run_metafs_timed(
        bin_path, home, repo, ["create", ws_names[0], "--json"], aug_path, expect_rc=0
    )
    assert cr_eq is not None
    wp = cr_eq["data"]["work_path"]
    main_p = os.path.join(wp, main_rel)
    other_p = os.path.join(wp, other_src_rel)
    write_text(main_p, v2_src)
    run_metafs_timed(
        bin_path, home, repo, ["snap", ws_names[0], "-m", "v2", "--json"], aug_path, expect_rc=0
    )
    b_v2 = _build(ws_names[0])
    assert b_v2["rc"] == 0 and b_v2["stdout"] == v2_out, (adapter, b_v2)

    eq_ts = float(int(time.time()))
    for ad in artifact_dirs:
        _set_tree_mtime(os.path.join(wp, ad), eq_ts)
    os.utime(main_p, (eq_ts, eq_ts))
    os.utime(other_p, (eq_ts, eq_ts))

    _, _, rb_eq = run_metafs_timed(
        bin_path, home, repo, ["restore", ws_names[0], f"{ws_names[0]}@base", "--discard-changes", "--json"], aug_path, expect_rc=0
    )
    mt_eq = os.stat(main_p).st_mtime
    b_after_eq = _build(ws_names[0])
    cases["equal_timestamp"] = {
        "pass": b_after_eq["rc"] == 0 and b_after_eq["stdout"] == v1_out and mt_eq > eq_ts,
        "aligned_ts": eq_ts,
        "src_mtime_after_rb": mt_eq,
        "bumped_mtime_ns": rb_eq["data"].get("bumped_mtime_ns") if rb_eq else None,
        "v2_build": b_v2,
        "post_rollback_build": b_after_eq,
    }

    # Case 2: future_artifact_mtime (+120s)
    _, _, cr_fut = run_metafs_timed(
        bin_path, home, repo, ["create", ws_names[1], "--json"], aug_path, expect_rc=0
    )
    assert cr_fut is not None
    wp2 = cr_fut["data"]["work_path"]
    main_p2 = os.path.join(wp2, main_rel)
    write_text(main_p2, v2_fut_src)
    run_metafs_timed(
        bin_path, home, repo, ["snap", ws_names[1], "-m", "v2-fut", "--json"], aug_path, expect_rc=0
    )
    b_v2_fut = _build(ws_names[1])
    assert b_v2_fut["rc"] == 0 and b_v2_fut["stdout"] == v2_fut_out, (adapter, b_v2_fut)

    fut_ts = float(int(time.time()) + 120)
    art_paths = [os.path.join(wp2, ad) for ad in artifact_dirs]
    for ap in art_paths:
        _set_tree_mtime(ap, fut_ts)

    _, _, rb_fut = run_metafs_timed(
        bin_path, home, repo, ["restore", ws_names[1], f"{ws_names[1]}@base", "--discard-changes", "--json"], aug_path, expect_rc=0
    )
    mt_fut = os.stat(main_p2).st_mtime
    art_max_after = _max_mtime_in_dirs(art_paths)
    b_after_fut = _build(ws_names[1])
    cases["future_artifact_mtime"] = {
        "pass": b_after_fut["rc"] == 0 and b_after_fut["stdout"] == v1_out and mt_fut > art_max_after,
        "future_ts": fut_ts,
        "artifact_max_mtime_after_rb": art_max_after,
        "src_mtime_after_rb": mt_fut,
        "bumped_mtime_ns": rb_fut["data"].get("bumped_mtime_ns") if rb_fut else None,
        "v2_build": b_v2_fut,
        "post_rollback_build": b_after_fut,
    }

    cleanup = rm_all_and_gc(bin_path, home, repo, ws_names, aug_path)
    passed = all(c["pass"] for c in cases.values()) and cleanup["refs_clean"]
    return {"pass": passed, "cases": cases, "cleanup": cleanup}


def test_4_anti_stale(
    bin_path: str,
    fs_name: str,
    mnt: str,
    aug_path: str,
) -> Dict[str, Any]:
    t_dir = os.path.join(mnt, "t4_stale")
    os.makedirs(t_dir)
    tc = detect_toolchains(aug_path)
    results: Dict[str, Any] = {"toolchains_detected": tc, "languages": {}}
    try:
        if tc["cpp"]:
            cxx = tc["cpp"]
            ld = os.path.join(t_dir, "cpp")
            repo, home, ws_root = os.path.join(ld, "repo"), os.path.join(ld, "home"), os.path.join(ld, "nodes")
            os.makedirs(home)
            write_text(
                os.path.join(repo, "CMakeLists.txt"),
                "cmake_minimum_required(VERSION 3.16)\n"
                "project(metafs_stale_probe CXX)\n"
                "set(CMAKE_CXX_STANDARD 17)\n"
                "add_executable(probe src/main.cpp)\n"
                "target_include_directories(probe PRIVATE include)\n",
            )
            write_text(os.path.join(repo, "include", "version.h"), '#pragma once\n#define PROBE_VERSION "V1_BASE"\n')
            write_text(os.path.join(repo, "include", "extra.h"), '#pragma once\n#define EXTRA_TAG "OK"\n')
            write_text(
                os.path.join(repo, "src", "main.cpp"),
                '#include <iostream>\n#include "version.h"\n#include "extra.h"\n'
                'int main() { std::cout << PROBE_VERSION << ":" << EXTRA_TAG << std::endl; return 0; }\n',
            )
            write_text(os.path.join(repo, ".gitignore"), "build/\n")
            git_init_and_commit(repo, "cpp stale probe V1", aug_path)
            cmd = f'cmake -S . -B build -G Ninja -DCMAKE_CXX_COMPILER="{cxx}" >/dev/null && cmake --build build >/dev/null && ./build/probe'
            results["languages"]["cpp"] = _run_anti_stale_lang(
                bin_path, home, repo, ws_root, "cpp", cmd,
                "include/version.h", "src/main.cpp", ["build"],
                "V1_BASE:OK",
                '#pragma once\n#define PROBE_VERSION "V2_EDIT"\n', "V2_EDIT:OK",
                '#pragma once\n#define PROBE_VERSION "V2_FUTURE"\n', "V2_FUTURE:OK",
                aug_path,
            )
            safe_rmtree(ld, aug_path)

        if tc["rust"]:
            ld = os.path.join(t_dir, "rust")
            repo, home, ws_root = os.path.join(ld, "repo"), os.path.join(ld, "home"), os.path.join(ld, "nodes")
            os.makedirs(home)
            write_text(
                os.path.join(repo, "Cargo.toml"),
                '[package]\nname = "rust_stale_probe"\nversion = "0.1.0"\nedition = "2021"\n',
            )
            write_text(os.path.join(repo, "src", "msg.rs"), 'pub fn tag() -> &\'static str { "OK" }\n')
            write_text(
                os.path.join(repo, "src", "main.rs"),
                'mod msg;\nfn main() { println!("RUST_V1_BASE:{}", msg::tag()); }\n',
            )
            write_text(os.path.join(repo, ".gitignore"), "target/\n")
            git_init_and_commit(repo, "rust stale probe V1", aug_path)
            results["languages"]["rust"] = _run_anti_stale_lang(
                bin_path, home, repo, ws_root, "rust",
                "cargo build --offline -q && ./target/debug/rust_stale_probe",
                "src/main.rs", "src/msg.rs", ["target"],
                "RUST_V1_BASE:OK",
                'mod msg;\nfn main() { println!("RUST_V2_EDIT:{}", msg::tag()); }\n', "RUST_V2_EDIT:OK",
                'mod msg;\nfn main() { println!("RUST_V2_FUTURE:{}", msg::tag()); }\n', "RUST_V2_FUTURE:OK",
                aug_path,
            )
            safe_rmtree(ld, aug_path)

        if tc["zig"]:
            ld = os.path.join(t_dir, "zig")
            repo, home, ws_root = os.path.join(ld, "repo"), os.path.join(ld, "home"), os.path.join(ld, "nodes")
            os.makedirs(home)
            write_text(
                os.path.join(repo, "build.zig"),
                'const std = @import("std");\n'
                'pub fn build(b: *std.Build) void {\n'
                '    const target = b.standardTargetOptions(.{});\n'
                '    const optimize = b.standardOptimizeOption(.{});\n'
                '    const exe = b.addExecutable(.{\n'
                '        .name = "zig_stale_probe",\n'
                '        .root_module = b.createModule(.{\n'
                '            .root_source_file = b.path("src/main.zig"),\n'
                '            .target = target,\n'
                '            .optimize = optimize,\n'
                '        }),\n'
                '    });\n'
                '    b.installArtifact(exe);\n'
                '}\n',
            )
            write_text(os.path.join(repo, "src", "msg.zig"), 'pub const tag = "OK";\n')
            write_text(
                os.path.join(repo, "src", "main.zig"),
                'const std = @import("std");\nconst msg = @import("msg.zig");\n'
                'pub fn main() void {\n    std.debug.print("ZIG_V1_BASE:{s}\\n", .{msg.tag});\n}\n',
            )
            write_text(os.path.join(repo, ".gitignore"), ".zig-cache/\nzig-out/\n")
            git_init_and_commit(repo, "zig stale probe V1", aug_path)
            results["languages"]["zig"] = _run_anti_stale_lang(
                bin_path, home, repo, ws_root, "zig",
                "zig build && ./zig-out/bin/zig_stale_probe 2>&1",
                "src/main.zig", "src/msg.zig", [".zig-cache", "zig-out"],
                "ZIG_V1_BASE:OK",
                'const std = @import("std");\nconst msg = @import("msg.zig");\npub fn main() void {\n    std.debug.print("ZIG_V2_EDIT:{s}\\n", .{msg.tag});\n}\n',
                "ZIG_V2_EDIT:OK",
                'const std = @import("std");\nconst msg = @import("msg.zig");\npub fn main() void {\n    std.debug.print("ZIG_V2_FUTURE:{s}\\n", .{msg.tag});\n}\n',
                "ZIG_V2_FUTURE:OK",
                aug_path,
            )
            safe_rmtree(ld, aug_path)

        assert len(results["languages"]) >= 1, f"no supported toolchain found: {tc}"
        all_ok = all(v["pass"] for v in results["languages"].values())
        assert all_ok, results
        results["pass"] = True
        return results
    finally:
        safe_rmtree(t_dir, aug_path)
        os.sync()


# ---------------------------------------------------------------------------
# Test 5: SIGKILL Crash Recovery & <defunct> Zombie PGID Slot Reclaim
# ---------------------------------------------------------------------------

def test_5_sigkill_recovery(
    bin_path: str,
    fs_name: str,
    mnt: str,
    aug_path: str,
) -> Dict[str, Any]:
    t_dir = os.path.join(mnt, "t5_sigkill")
    repo = os.path.join(t_dir, "repo")
    home = os.path.join(t_dir, "home")
    ws_root = os.path.join(t_dir, "nodes")
    os.makedirs(repo)
    os.makedirs(home)

    wrap: Optional[subprocess.Popen] = None
    leader_pid: Optional[int] = None
    grand_pid: Optional[int] = None
    try:
        write_text(os.path.join(repo, "hello.txt"), "sigkill-v1\n")
        git_init_and_commit(repo, "sigkill repo", aug_path)
        run_metafs_timed(
            bin_path, home, repo, ["sys", "init", "--ws-root", ws_root, "--json"], aug_path, expect_rc=0
        )
        run_metafs_timed(bin_path, home, repo, ["create", "ws-sig", "--json"], aug_path, expect_rc=0)

        db_path = os.path.join(home, "resources.db")
        leader_f = os.path.join(t_dir, "leader.pid")
        grand_f = os.path.join(t_dir, "grand.pid")
        wrap = subprocess.Popen(
            [
                bin_path,
                "exec",
                "ws-sig",
                "--",
                "sh",
                "-c",
                f'echo $$ > "{leader_f}"; sleep 60 & echo $! > "{grand_f}"; wait',
            ],
            cwd=repo,
            env=make_env(aug_path, metafs_home=home),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        for _ in range(100):
            if os.path.exists(leader_f) and os.path.exists(grand_f):
                l_txt = read_text(leader_f).strip()
                g_txt = read_text(grand_f).strip()
                if l_txt and g_txt:
                    break
            time.sleep(0.05)
        assert os.path.exists(leader_f) and os.path.exists(grand_f), "leader/grand pid files missing"
        leader_pid = int(read_text(leader_f).strip())
        grand_pid = int(read_text(grand_f).strip())
        time.sleep(0.1)

        conn = sqlite3.connect(db_path)
        srow = conn.execute(
            "SELECT holder_pid, holder_pgid, pgid_start_time_ms FROM build_slot_leases"
        ).fetchone()
        conn.close()
        assert srow is not None, "no build_slot_leases row found"

        clk_tck = os.sysconf("SC_CLK_TCK")
        btime = read_btime()
        _, _, l_ticks = read_proc_stat(leader_pid)
        expected_pgid_start_ms = btime * 1000 + (l_ticks * 1000) // clk_tck
        diff_ms = abs(int(srow[2]) - expected_pgid_start_ms)
        assert diff_ms <= 20, f"pgid_start_time_ms drift {diff_ms}ms > 20ms"

        # SIGKILL metafs wrapper; grandchild keeps PGID alive
        os.kill(wrap.pid, signal.SIGKILL)
        wrap.wait(timeout=10)
        wrap = None
        time.sleep(0.2)

        _, _, doc_alive = run_metafs_timed(
            bin_path, home, repo, ["sys", "doctor", "--repair", "--json"], aug_path, expect_rc=0
        )
        assert doc_alive is not None and doc_alive["data"]["zombie_slots_found"] == 0, doc_alive

        _, _, rm_blk = run_metafs_timed(
            bin_path, home, repo, ["rm", "ws-sig", "--discard-unexported", "--json"], aug_path, expect_rc=3
        )
        assert rm_blk is not None and rm_blk["error"]["code"] == "ACTIVE_LEASE", rm_blk

        # Kill grandchild and wait for leader to become zombie or vanish
        os.kill(grand_pid, signal.SIGKILL)
        grand_pid = None
        leader_state_after = "running"
        for _ in range(60):
            try:
                st, _, _ = read_proc_stat(leader_pid)
                leader_state_after = st
                if st == "Z":
                    break
            except FileNotFoundError:
                leader_state_after = "gone"
                break
            time.sleep(0.05)
        assert leader_state_after in ("Z", "gone"), f"unexpected leader state: {leader_state_after}"

        _, _, doc_reap = run_metafs_timed(
            bin_path, home, repo, ["sys", "doctor", "--repair", "--json"], aug_path, expect_rc=0
        )
        assert doc_reap is not None
        assert doc_reap["data"]["zombie_slots_reclaimed"] == 1, doc_reap
        assert doc_reap["data"]["healthy"] is True, doc_reap

        cleanup = rm_all_and_gc(bin_path, home, repo, ["ws-sig"], aug_path)
        assert cleanup["all_rm_ok"] and cleanup["refs_clean"], cleanup

        return {
            "pass": True,
            "recorded_pgid_start_ms": srow[2],
            "expected_pgid_start_ms": expected_pgid_start_ms,
            "diff_ms": diff_ms,
            "leader_pid": leader_pid,
            "leader_state_after": leader_state_after,
            "alive_zombie_found": doc_alive["data"]["zombie_slots_found"],
            "rm_blocked_code": rm_blk["error"]["code"],
            "zombie_slots_reclaimed": doc_reap["data"]["zombie_slots_reclaimed"],
            "healthy_after_repair": doc_reap["data"]["healthy"],
            "cleanup": cleanup,
        }
    finally:
        for pid in (grand_pid, leader_pid):
            if pid:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        if wrap is not None:
            try:
                wrap.kill()
                wrap.wait(timeout=5)
            except Exception:
                pass
        safe_rmtree(t_dir, aug_path)
        os.sync()


# ---------------------------------------------------------------------------
# Test 6: 10k-File `create` Latency & 10x Concurrent Physical Space Reuse
# ---------------------------------------------------------------------------

def _gen_source_text(idx: int, ext: str, target_bytes: int, rng: random.Random) -> bytes:
    lines: List[str] = []
    if ext == ".rs":
        lines.append(f"pub fn compute_{idx}(x: u64) -> u64 {{\n")
        lines.append(f"    let mut acc: u64 = x.wrapping_add({idx * 17 + 3});\n")
    elif ext == ".zig":
        lines.append(f"pub fn compute_{idx}(x: u64) u64 {{\n")
        lines.append(f"    var acc: u64 = x +% @as(u64, {idx * 17 + 3});\n")
    else:
        lines.append("#include <stdint.h>\n")
        lines.append(f"uint64_t compute_{idx}(uint64_t x) {{\n")
        lines.append(f"    uint64_t acc = x + {idx * 17 + 3}ULL;\n")
    step = 0
    cur_len = sum(len(s) for s in lines)
    while cur_len < target_bytes - 48:
        k = rng.randint(1, 0xFFFF) | 1
        if ext == ".rs":
            ln = f"    acc = acc.wrapping_mul({k}).rotate_left({(step % 13) + 1}); // step {step}\n"
        elif ext == ".zig":
            ln = f"    acc = (acc *% {k}) ^ (acc >> {(step % 11) + 1}); // step {step}\n"
        else:
            ln = f"    acc = (acc * {k}ULL) ^ (acc >> {(step % 11) + 1}); /* step {step} */\n"
        lines.append(ln)
        cur_len += len(ln)
        step += 1
    if ext == ".rs":
        lines.append("    acc\n}\n")
    else:
        lines.append("    return acc;\n}\n")
    return "".join(lines).encode("utf-8")


def create_synthetic_10k_repo(repo_dir: str, aug_path: str, seed: int = 42) -> Dict[str, Any]:
    """Generate 10,000-file synthetic repo (100 subdirs x 100 files, ~48 MiB)."""
    os.makedirs(repo_dir, exist_ok=True)
    rng = random.Random(seed + 10000)
    exts = (".rs", ".cpp", ".zig")
    src_root = os.path.join(repo_dir, "src")
    n_dirs = 100
    n_per_dir = 100
    for d in range(n_dirs):
        os.makedirs(os.path.join(src_root, f"dir_{d:02d}"), exist_ok=True)
    for d in range(n_dirs):
        ddir = os.path.join(src_root, f"dir_{d:02d}")
        for j in range(n_per_dir):
            idx = d * n_per_dir + j
            ext = exts[idx % len(exts)]
            size = rng.randint(2048, 8192)
            with open(os.path.join(ddir, f"file_{idx:05d}{ext}"), "wb") as f:
                f.write(_gen_source_text(idx, ext, size, rng))

    write_text(os.path.join(repo_dir, "README.md"), "# Synthetic MetaFS 10k repo\n")
    write_text(os.path.join(repo_dir, ".gitignore"), "build/\n.env.local\n")
    write_text(os.path.join(repo_dir, ".env.local"), "METAFS_LOCAL_SEED=true\nAPI_MODE=offline\n")

    build_dir = os.path.join(repo_dir, "build")
    os.makedirs(build_dir)
    payload_512k = os.urandom(512 * 1024)
    for j in range(50):
        with open(os.path.join(build_dir, f"artifact_{j:02d}.o"), "wb") as f:
            f.write(payload_512k)

    head_sha = git_init_and_commit(repo_dir, "initial synthetic 10k repo", aug_path)
    src_count, src_logical = dir_logical_bytes(src_root)
    cloned_count, cloned_logical = dir_logical_bytes(repo_dir, exclude_top={".git", "build"})
    return {
        "head_sha": head_sha,
        "subdirs": n_dirs,
        "files_per_subdir": n_per_dir,
        "src_count": src_count,
        "src_logical_bytes": src_logical,
        "cloned_count": cloned_count,
        "cloned_logical_bytes": cloned_logical,
    }


def _run_seq_10k(
    label: str,
    bin_path: str,
    home: str,
    repo: str,
    rounds: int,
    aug_path: str,
) -> Dict[str, Any]:
    wall_samples: List[float] = []
    internal_samples: List[float] = []
    names = [f"ws-{label}-{i}" for i in range(rounds)]
    for name in names:
        wms, _, j = run_metafs_timed(
            bin_path, home, repo, ["create", name, "--json"], aug_path, expect_rc=0
        )
        assert j is not None and j["ok"] is True, j
        assert j["data"]["backend_used"] == "ficlone", j
        assert j["data"].get("origin_kind") == "host", j
        wall_samples.append(wms)
        if j["data"].get("duration_ms") is not None:
            internal_samples.append(float(j["data"]["duration_ms"]))
    cleanup = rm_all_and_gc(bin_path, home, repo, names, aug_path)
    assert cleanup["all_rm_ok"] and cleanup["refs_clean"], cleanup
    return {
        "bin_path": bin_path,
        "rounds": rounds,
        "wall_ms": summarize_ms(wall_samples),
        "internal_duration_ms": summarize_ms(internal_samples),
        "cleanup": cleanup,
    }


def parse_btrfs_space_output(raw: str) -> Dict[str, Any]:
    """Parse `btrfs filesystem usage -b` or `btrfs filesystem df -b` output."""
    data_used: Optional[int] = None
    meta_used: Optional[int] = None
    data_profile: Optional[str] = None
    meta_profile: Optional[str] = None
    pat = re.compile(r"^\s*(Data|Metadata),\s*([^:\s]+):.*?(?:Used:|used=)(\d+)", re.IGNORECASE | re.MULTILINE)
    for m in pat.finditer(raw):
        kind = m.group(1).lower()
        profile = m.group(2).strip()
        used = int(m.group(3))
        if kind == "data":
            data_used = used
            data_profile = profile
        elif kind == "metadata":
            meta_used = used
            meta_profile = profile
    return {
        "data_used_bytes": data_used,
        "data_profile": data_profile,
        "metadata_used_bytes": meta_used,
        "metadata_profile": meta_profile,
    }


def read_btrfs_space(mount_point: str, aug_path: str) -> Dict[str, Any]:
    """Read btrfs Data/Metadata used bytes via `usage -b` (fallback `df -b`)."""
    btrfs_exe = which_aug("btrfs", aug_path)
    if not btrfs_exe:
        raise RuntimeError("btrfs tool not found in augmented PATH")
    p_usage = run_cmd([btrfs_exe, "filesystem", "usage", "-b", mount_point], env=make_env(aug_path), check=False)
    if p_usage.returncode == 0:
        parsed = parse_btrfs_space_output(p_usage.stdout)
        if parsed["data_used_bytes"] is not None and parsed["metadata_used_bytes"] is not None:
            parsed["source"] = "btrfs_filesystem_usage"
            parsed["raw"] = p_usage.stdout.strip()
            return parsed
    p_df = run_cmd([btrfs_exe, "filesystem", "df", "-b", mount_point], env=make_env(aug_path), check=False)
    if p_df.returncode == 0:
        parsed = parse_btrfs_space_output(p_df.stdout)
        if parsed["data_used_bytes"] is not None and parsed["metadata_used_bytes"] is not None:
            parsed["source"] = "btrfs_filesystem_df"
            parsed["raw"] = p_df.stdout.strip()
            return parsed
    raise RuntimeError(
        f"failed to read btrfs space for {mount_point}: "
        f"usage_rc={p_usage.returncode} df_rc={p_df.returncode} "
        f"usage_err={p_usage.stderr.strip()} df_err={p_df.stderr.strip()}"
    )


def filefrag_shared_spot_check(work_path: str, aug_path: str, limit: int = 20) -> Dict[str, Any]:
    """Check up to `limit` cloned files under src/dir_00 for shared extent flags."""
    filefrag_exe = which_aug("filefrag", aug_path)
    if not filefrag_exe:
        return {"available": False, "checked_files": 0, "shared_files": 0, "inline_files": 0, "non_shared_count": 0, "non_shared_samples": []}
    sample_dir = os.path.join(work_path, "src", "dir_00")
    if not os.path.isdir(sample_dir):
        return {"available": True, "checked_files": 0, "shared_files": 0, "inline_files": 0, "non_shared_count": 0, "non_shared_samples": [], "error": "missing src/dir_00"}
    files = sorted(
        os.path.join(sample_dir, fn)
        for fn in os.listdir(sample_dir)
        if os.path.isfile(os.path.join(sample_dir, fn))
    )[:limit]
    ext_re = re.compile(r"^\s*\d+:\s+\d+\.\.\s*\d+:")
    shared_files = 0
    inline_files = 0
    non_shared_samples: List[Dict[str, Any]] = []
    for fp in files:
        p = run_cmd([filefrag_exe, "-v", fp], env=make_env(aug_path), check=False)
        if p.returncode != 0:
            non_shared_samples.append({"file": os.path.relpath(fp, work_path), "rc": p.returncode, "stderr": p.stderr.strip()})
            continue
        ext_lines = [ln.strip() for ln in p.stdout.splitlines() if ext_re.match(ln)]
        if not ext_lines:
            non_shared_samples.append({"file": os.path.relpath(fp, work_path), "reason": "no_extent_lines"})
            continue
        flags_list = [ln.split(":")[-1].strip().split(",") for ln in ext_lines]
        all_shared = all("shared" in fl for fl in flags_list)
        all_inline = all("inline" in fl for fl in flags_list)
        if all_shared:
            shared_files += 1
        elif all_inline:
            inline_files += 1
        else:
            non_shared_samples.append({"file": os.path.relpath(fp, work_path), "extents": ext_lines[:5]})
    return {
        "available": True,
        "checked_files": len(files),
        "shared_files": shared_files,
        "inline_files": inline_files,
        "non_shared_count": len(non_shared_samples),
        "non_shared_samples": non_shared_samples,
    }


def test_6_bench_10k(
    bin_path: str,
    baseline_bin: Optional[str],
    fs_name: str,
    mnt: str,
    host_run_dir: str,
    rounds: int,
    aug_path: str,
) -> Dict[str, Any]:
    t_dir = os.path.join(mnt, "t6_10k")
    repo = os.path.join(t_dir, "repo")
    ws_root = os.path.join(t_dir, "nodes")
    home = os.path.join(host_run_dir, f"t6_home_{fs_name}")
    os.makedirs(home)
    try:
        statvfs_entry = fs_used_bytes(mnt)
        print(f"[{fs_name}] statvfs before 10k repo: {statvfs_entry}", flush=True)
        print(f"[{fs_name}] generating 10k synthetic repo (100x100) ...", flush=True)
        repo_info = create_synthetic_10k_repo(repo, aug_path, seed=42)
        statvfs_after_repo = fs_used_bytes(mnt)
        print(f"[{fs_name}] statvfs after 10k repo: {statvfs_after_repo}", flush=True)
        _, _, init_j = run_metafs_timed(
            bin_path, home, repo, ["sys", "init", "--ws-root", ws_root, "--exclude", "build", "--json"], aug_path, expect_rc=0
        )
        assert init_j is not None and init_j["data"]["cow_capability"] == "ficlone", init_j

        baseline_res = None
        if baseline_bin:
            print(f"[{fs_name}] running baseline 10k sequential create (n={rounds}) ...", flush=True)
            baseline_res = _run_seq_10k("base", baseline_bin, home, repo, rounds, aug_path)

        print(f"[{fs_name}] running candidate 10k sequential create (n={rounds}) ...", flush=True)
        new_res = _run_seq_10k("new", bin_path, home, repo, rounds, aug_path)

        speedup_wall = None
        speedup_internal = None
        if baseline_res:
            b_wm = baseline_res["wall_ms"].get("median_ms", 0.0)
            n_wm = new_res["wall_ms"].get("median_ms", 0.0)
            if b_wm > 0 and n_wm > 0:
                speedup_wall = round(b_wm / n_wm, 3)
            b_im = baseline_res["internal_duration_ms"].get("median_ms", 0.0)
            n_im = new_res["internal_duration_ms"].get("median_ms", 0.0)
            if b_im > 0 and n_im > 0:
                speedup_internal = round(b_im / n_im, 3)

        # 10x concurrent create + physical space reuse
        print(f"[{fs_name}] running 10x concurrent 10k create ...", flush=True)
        n_conc = 10
        conc_names = [f"ws-c-{i}" for i in range(n_conc)]
        before = fs_used_bytes(mnt)
        btrfs_before = read_btrfs_space(mnt, aug_path) if fs_name == "btrfs" else None

        def _create_one(name: str) -> Dict[str, Any]:
            wms, proc, j = run_metafs_timed(
                bin_path, home, repo, ["create", name, "--json"], aug_path, expect_rc=None
            )
            combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
            busy = ("SQLITE_BUSY" in combined) or ("database is locked" in combined.lower())
            data = j.get("data", {}) if isinstance(j, dict) else {}
            return {
                "name": name,
                "rc": proc.returncode,
                "ok": bool(j.get("ok")) if isinstance(j, dict) else False,
                "backend_used": data.get("backend_used"),
                "origin_kind": data.get("origin_kind"),
                "work_path": data.get("work_path"),
                "wall_ms": round(wms, 2),
                "internal_duration_ms": data.get("duration_ms"),
                "sqlite_busy": busy,
                "stderr_tail": proc.stderr[-300:] if proc.returncode != 0 else "",
            }

        t0 = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(max_workers=n_conc) as ex:
            conc_items = list(ex.map(_create_one, conc_names))
        conc_total_wall_ms = (time.perf_counter() - t0) * 1000.0
        after = fs_used_bytes(mnt)
        btrfs_after = read_btrfs_space(mnt, aug_path) if fs_name == "btrfs" else None

        delta_bytes = after["used_bytes"] - before["used_bytes"]
        single_logical = repo_info["cloned_logical_bytes"]
        ratio = delta_bytes / float(single_logical)
        du_sb_sum = sum(
            dir_du_bytes(r["work_path"], apparent=True)
            for r in conc_items
            if r["work_path"] and os.path.isdir(r["work_path"])
        )
        du_alloc_sum = sum(
            dir_du_bytes(r["work_path"], apparent=False)
            for r in conc_items
            if r["work_path"] and os.path.isdir(r["work_path"])
        )

        btrfs_data_delta: Optional[int] = None
        btrfs_data_ratio: Optional[float] = None
        btrfs_meta_delta: Optional[int] = None
        filefrag_check: Optional[Dict[str, Any]] = None
        if fs_name == "btrfs" and btrfs_before and btrfs_after:
            btrfs_data_delta = int(btrfs_after["data_used_bytes"]) - int(btrfs_before["data_used_bytes"])
            btrfs_data_ratio = btrfs_data_delta / float(single_logical)
            btrfs_meta_delta = int(btrfs_after["metadata_used_bytes"]) - int(btrfs_before["metadata_used_bytes"])
            ws0 = next((r["work_path"] for r in conc_items if r["name"] == "ws-c-0" and r["work_path"]), None)
            if ws0 and os.path.isdir(ws0):
                filefrag_check = filefrag_shared_spot_check(ws0, aug_path, limit=20)

        ok_count = sum(1 for r in conc_items if r["rc"] == 0 and r["ok"])
        ficlone_count = sum(1 for r in conc_items if r["backend_used"] == "ficlone")
        sqlite_busy_count = sum(1 for r in conc_items if r["sqlite_busy"])
        ok_names = [r["name"] for r in conc_items if r["rc"] == 0 and r["ok"]]
        cleanup = rm_all_and_gc(bin_path, home, repo, ok_names, aug_path)

        conc_res: Dict[str, Any] = {
            "n": n_conc,
            "ok_count": ok_count,
            "ficlone_count": ficlone_count,
            "sqlite_busy_count": sqlite_busy_count,
            "total_wall_ms": round(conc_total_wall_ms, 2),
            "per_create_wall_ms": summarize_ms([r["wall_ms"] for r in conc_items]),
            "statvfs_before": before,
            "statvfs_after": after,
            "physical_delta_bytes": delta_bytes,
            "single_logical_bytes": single_logical,
            "physical_ratio_vs_single_logical": round(ratio, 4),
            "target_ratio_lt_1_5x": ratio < 1.5,
            "du_sb_sum_bytes": du_sb_sum,
            "du_alloc_sum_bytes": du_alloc_sum,
            "du_caveat": "du sums per-workspace apparent/block counts and overcounts shared FICLONE extents; physical delta uses statvfs after sync (includes external git indexes & fs metadata).",
            "cleanup": cleanup,
            "per_workspace": conc_items,
        }
        if fs_name == "btrfs":
            conc_res.update({
                "btrfs_space_before": btrfs_before,
                "btrfs_space_after": btrfs_after,
                "btrfs_data_used_delta_bytes": btrfs_data_delta,
                "btrfs_data_ratio": round(btrfs_data_ratio, 4) if btrfs_data_ratio is not None else None,
                "btrfs_metadata_used_delta_bytes": btrfs_meta_delta,
                "btrfs_metadata_profile": btrfs_after.get("metadata_profile") if btrfs_after else None,
                "btrfs_space_caveat": "Default mkfs.btrfs uses Metadata, DUP (2x replicated on loopback), so 100k cloned inodes add substantial physical metadata even with zero cloned data; data_used_delta isolates real data extents (including 10 external git indexes).",
                "filefrag_spot_check": filefrag_check,
            })

        assert ok_count == n_conc, conc_res
        assert ficlone_count == n_conc, conc_res
        assert sqlite_busy_count == 0, conc_res
        if fs_name == "xfs":
            assert ratio < 1.5, conc_res
        else:
            assert btrfs_data_ratio is not None and btrfs_data_ratio < 0.5, conc_res
            assert ratio < 2.5, conc_res
            assert filefrag_check is not None and filefrag_check["checked_files"] > 0, conc_res
            assert filefrag_check["non_shared_count"] == 0, conc_res
        assert cleanup["all_rm_ok"] and cleanup["refs_clean"], cleanup

        return {
            "pass": True,
            "statvfs_entry": statvfs_entry,
            "statvfs_after_repo": statvfs_after_repo,
            "repo_info": repo_info,
            "baseline_sequential": baseline_res,
            "candidate_sequential": new_res,
            "speedup_median_wall": speedup_wall,
            "speedup_median_internal": speedup_internal,
            "concurrent_10x": conc_res,
        }
    finally:
        safe_rmtree(t_dir, aug_path)
        safe_rmtree(home, aug_path)
        os.sync()


# ---------------------------------------------------------------------------
# Per-FS runner & CLI
# ---------------------------------------------------------------------------

def run_fs_suite(
    fs_name: str,
    bin_path: str,
    baseline_bin: Optional[str],
    host_run_dir: str,
    aug_path: str,
    registry: MountRegistry,
    skip_bench: bool,
    rounds: int,
) -> Dict[str, Any]:
    fs_dir = os.path.join(host_run_dir, f"loop_{fs_name}")
    fs_result: Dict[str, Any] = {"fs": fs_name, "tests": {}, "pass": False}
    mnt_entry: Optional[Dict[str, Any]] = None
    try:
        print(f"\n=== [{fs_name}] mounting 2G loopback image ===", flush=True)
        img_path, mnt_path = mount_loop_fs(fs_name, fs_dir, "2G", aug_path, registry)
        mnt_entry = registry.entries[-1]
        fs_result["image_path"] = img_path
        fs_result["mount_point"] = mnt_path

        tests: List[Tuple[str, Any]] = [
            ("test_1_full_lifecycle", lambda: test_1_full_lifecycle(bin_path, fs_name, mnt_path, aug_path)),
            ("test_2_pool_init_e2e", lambda: test_2_pool_init_e2e(bin_path, fs_name, host_run_dir, aug_path, registry)),
            ("test_3_physical_block_sharing", lambda: test_3_physical_block_sharing(bin_path, fs_name, mnt_path, host_run_dir, aug_path)),
            ("test_4_anti_stale", lambda: test_4_anti_stale(bin_path, fs_name, mnt_path, aug_path)),
            ("test_5_sigkill_recovery", lambda: test_5_sigkill_recovery(bin_path, fs_name, mnt_path, aug_path)),
        ]
        if not skip_bench:
            tests.append(
                (
                    "test_6_bench_10k",
                    lambda: test_6_bench_10k(bin_path, baseline_bin, fs_name, mnt_path, host_run_dir, rounds, aug_path),
                )
            )
        else:
            fs_result["tests"]["test_6_bench_10k"] = {"skipped": True, "pass": True}

        for name, fn in tests:
            print(f"[{fs_name}] running {name} ...", flush=True)
            t0 = time.perf_counter()
            try:
                res = fn()
                res["elapsed_s"] = round(time.perf_counter() - t0, 2)
                fs_result["tests"][name] = res
                print(f"[{fs_name}] PASS {name} ({res['elapsed_s']}s)", flush=True)
            except Exception as exc:
                elapsed = round(time.perf_counter() - t0, 2)
                fs_result["tests"][name] = {
                    "pass": False,
                    "elapsed_s": elapsed,
                    "error": f"{type(exc).__name__}: {exc}",
                }
                print(f"[{fs_name}] FAIL {name} ({elapsed}s): {exc}", file=sys.stderr, flush=True)

        fs_result["pass"] = all(t.get("pass") is True for t in fs_result["tests"].values())
    except Exception as exc:
        fs_result["setup_error"] = f"{type(exc).__name__}: {exc}"
        fs_result["pass"] = False
        print(f"[{fs_name}] SETUP FAIL: {exc}", file=sys.stderr, flush=True)
    finally:
        if mnt_entry is not None:
            registry.cleanup_entry(mnt_entry)
        else:
            safe_rmtree(fs_dir, aug_path)
    return fs_result


def collect_env(aug_path: str) -> Dict[str, Any]:
    uname = run_cmd(["uname", "-a"], env=make_env(aug_path), check=False).stdout.strip()
    git_v = run_cmd(["git", "--version"], env=make_env(aug_path), check=False).stdout.strip()
    btrfs_v = run_cmd(["btrfs", "--version"], env=make_env(aug_path), check=False).stdout.strip() if which_aug("btrfs", aug_path) else "MISSING"
    xfs_v = run_cmd(["mkfs.xfs", "-V"], env=make_env(aug_path), check=False).stdout.strip() if which_aug("mkfs.xfs", aug_path) else "MISSING"
    return {
        "platform": platform.platform(),
        "python": sys.version.split()[0],
        "uname": uname,
        "cpus": os.cpu_count() or 1,
        "euid": os.geteuid(),
        "git": git_v,
        "btrfs_progs": btrfs_v,
        "xfsprogs": xfs_v,
        "toolchains": detect_toolchains(aug_path),
    }


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Native Linux btrfs/xfs FICLONE E2E, pool init, and 10k benchmark runner."
    )
    parser.add_argument("--bin", dest="bin_path", required=True, help="Path to Linux metafs binary")
    parser.add_argument("--baseline-bin", default=None, help="Optional baseline metafs binary for 10k BEFORE/AFTER")
    parser.add_argument("--fs", default="btrfs,xfs", help="Comma-separated filesystems to test (btrfs,xfs)")
    parser.add_argument("--work-dir", default=None, help="Optional scratch directory on ext4/host")
    parser.add_argument("--output", default=None, help="Optional output JSON report path")
    parser.add_argument("--skip-bench", action="store_true", help="Skip Test 6 (10k bench)")
    parser.add_argument("--rounds", type=int, default=5, help="Sequential rounds for Test 6 (default: 5)")
    return parser.parse_args(argv)


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parse_args(argv)
    if sys.platform != "linux":
        print("error: bench/run_linux_reflink_e2e.py must run on Linux", file=sys.stderr)
        return 2
    if args.rounds < 1:
        print("error: --rounds must be >= 1", file=sys.stderr)
        return 2

    fs_list = [f.strip().lower() for f in args.fs.split(",") if f.strip()]
    if not fs_list or any(f not in SUPPORTED_FS for f in fs_list):
        print(f"error: --fs entries must be subset of {SUPPORTED_FS}, got {fs_list}", file=sys.stderr)
        return 2

    bin_path = os.path.abspath(os.path.expanduser(args.bin_path))
    if not (os.path.isfile(bin_path) and os.access(bin_path, os.X_OK)):
        print(f"error: --bin not executable: {bin_path}", file=sys.stderr)
        return 2

    baseline_bin: Optional[str] = None
    if args.baseline_bin:
        baseline_bin = os.path.abspath(os.path.expanduser(args.baseline_bin))
        if not (os.path.isfile(baseline_bin) and os.access(baseline_bin, os.X_OK)):
            print(f"error: --baseline-bin not executable: {baseline_bin}", file=sys.stderr)
            return 2

    aug_path = build_augmented_path()
    registry = MountRegistry(aug_path)

    if args.work_dir:
        base_parent = os.path.abspath(os.path.expanduser(args.work_dir))
        os.makedirs(base_parent, exist_ok=True)
        host_run_dir = tempfile.mkdtemp(prefix="metafs_reflink_run_", dir=base_parent)
    else:
        host_run_dir = tempfile.mkdtemp(prefix="metafs_reflink_run_")

    report: Dict[str, Any] = {
        "env": collect_env(aug_path),
        "bin_path": bin_path,
        "baseline_bin": baseline_bin,
        "filesystems_requested": fs_list,
        "skip_bench": args.skip_bench,
        "rounds": args.rounds,
        "filesystems": {},
        "warnings": [],
        "all_passed": False,
    }

    try:
        for fs_name in fs_list:
            report["filesystems"][fs_name] = run_fs_suite(
                fs_name=fs_name,
                bin_path=bin_path,
                baseline_bin=baseline_bin,
                host_run_dir=host_run_dir,
                aug_path=aug_path,
                registry=registry,
                skip_bench=args.skip_bench,
                rounds=args.rounds,
            )
    finally:
        registry.cleanup_all()
        safe_rmtree(host_run_dir, aug_path)
        report["warnings"] = list(registry.warnings)

    report["all_passed"] = all(r.get("pass") is True for r in report["filesystems"].values())

    if args.output:
        out_path = os.path.abspath(os.path.expanduser(args.output))
        out_dir = os.path.dirname(out_path)
        if out_dir:
            os.makedirs(out_dir, exist_ok=True)
        with open(out_path, "w", encoding="utf-8") as f:
            json.dump(report, f, indent=2)
            f.write("\n")

    print("\n=== SUMMARY ===")
    for fs_name, fr in report["filesystems"].items():
        tests = fr.get("tests", {})
        passed = sum(1 for t in tests.values() if t.get("pass") is True)
        total = len(tests)
        print(f"[{fs_name}] pass={fr.get('pass')} ({passed}/{total})")
        for tname, tres in tests.items():
            if not tres.get("pass"):
                print(f"  FAIL {tname}: {tres.get('error', 'unknown')}")
    if report["warnings"]:
        print("WARNINGS:")
        for w in report["warnings"]:
            print(f"  - {w}")

    return 0 if report["all_passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
