#!/usr/bin/env python3
"""MetaFS M2 (Wave 3C) benchmark & real-world dogfooding suite.

Experiments:
  Exp 1  : 8-agent parallel C++ (25-TU template CMake+Ninja, clang++, ccache 4.14.4)
           Arm A (naive cp -R, no ccache, no slots)
           Arm B (MetaFS CoW + ccache, --no-slot --jobs 10)
           Arm C (MetaFS CoW + ccache + global build_slot_leases, --jobs 2)
  Exp 2a : 8-agent parallel Rust (offline serde 1.0.228 + serde_json 1.0.151)
           Cold naive vs MetaFS warm_target_cow (incl. honest probe of
           exec_env.zig:285 external --config gap and rust.zig:68-71 remap bug)
  Exp 2b : Stale-binary mtime hazard regression proof (Tree X T1 vs Tree Y T1-120s)
  Exp 3  : Optional external Zig monorepo 8-agent zero-pollution dogfooding (METAFS_DOGFOOD_REPO)
           (init, 8x create --exclude .claude, solo probe, 8x parallel exec,
            fork --copy-build-cache, diff, checkpoint, rollback, commit --dry-run,
            doctor, strict finally cleanup & post-flight assertions)

Stdlib-only Python 3.9.6 compatible. Zero writes inside METAFS_DOGFOOD_REPO.
"""

import argparse
import concurrent.futures
import hashlib
import json
import os
import platform
import re
import shutil
import sqlite3
import statistics
import struct
import subprocess
import sys
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import run_m0_bench as m0  # noqa: E402

REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, ".."))
DEBUG_BIN = os.path.join(REPO_ROOT, "zig-out", "bin", "metafs")
BENCH_BASE = "/private/tmp/metafs-m2-bench"
REL_PREFIX = os.path.join(BENCH_BASE, "rel-out")
REL_BIN = os.path.join(REL_PREFIX, "bin", "metafs")
DOGFOOD_REPO = os.environ.get("METAFS_DOGFOOD_REPO", "")
DOGFOOD_EDIT_FILE = os.environ.get("METAFS_DOGFOOD_EDIT_FILE", "src/main.zig")
DOGFOOD_BUILD_CMD = os.environ.get("METAFS_DOGFOOD_BUILD_CMD", "zig build")
DOGFOOD_EXCLUDES = [x for x in os.environ.get("METAFS_DOGFOOD_EXCLUDES", ".claude").split(",") if x]
DOGFOOD_EXPECTED_HEAD = os.environ.get("METAFS_DOGFOOD_EXPECTED_HEAD", "")
DOGFOOD_SENTINEL_FILE = os.environ.get("METAFS_DOGFOOD_SENTINEL_FILE", "")
DOGFOOD_HOME = "/private/tmp/metafs-dogfood-home"
DOGFOOD_WS_ROOT = "/private/tmp/metafs-dogfood-ws"


def compute_rust_warm_key(
    b0_tree_sha: bytes,
    cargo_lock_bytes: Optional[bytes],
    rustc_version: bytes,
) -> str:
    """Exact mirror of src/adapter/rust.zig:computeRustWarmKey."""
    h = hashlib.sha256()
    h.update(b"metafs:rust-warm-key:v1\x00")
    h.update(struct.pack("<Q", len(b0_tree_sha)) + b0_tree_sha)
    if cargo_lock_bytes is not None:
        h.update(b"\x01")
        h.update(struct.pack("<Q", len(cargo_lock_bytes)) + cargo_lock_bytes)
    else:
        h.update(b"\x00")
    h.update(struct.pack("<Q", len(rustc_version)) + rustc_version)
    return h.hexdigest()


def ensure_release_bin() -> str:
    if not os.path.isfile(REL_BIN):
        os.makedirs(REL_PREFIX, exist_ok=True)
        m0.run_cmd(["zig", "build", "-Doptimize=ReleaseSafe", "--prefix", REL_PREFIX], cwd=REPO_ROOT)
    return REL_BIN


def bin_info(path: str) -> Dict[str, Any]:
    st = os.stat(path)
    p = m0.run_cmd([path, "--version", "--json"], check=False)
    return {
        "path": path,
        "size_bytes": st.st_size,
        "size_mib": round(st.st_size / (1024 ** 2), 2),
        "version_rc": p.returncode,
        "version_json": json.loads(p.stdout) if p.returncode == 0 and p.stdout.strip().startswith("{") else p.stdout.strip(),
    }


def metafs_env(home_dir: str, extra: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    e = dict(os.environ)
    e["METAFS_HOME"] = home_dir
    if extra:
        e.update(extra)
    return e


def run_metafs(
    bin_path: str,
    home_dir: str,
    cwd: str,
    args: Sequence[str],
    extra_env: Optional[Dict[str, str]] = None,
    check: bool = True,
) -> subprocess.CompletedProcess:
    cmd = [bin_path] + list(args)
    return m0.run_cmd(cmd, cwd=cwd, env=metafs_env(home_dir, extra_env), check=check)


def _apfs_space(mount_point: str = "/System/Volumes/Data") -> Dict[str, Any]:
    os.sync()
    time.sleep(0.8)
    os.sync()
    sv = os.statvfs(mount_point)
    bavail_bytes = sv.f_bavail * sv.f_frsize
    used_statvfs = (sv.f_blocks - sv.f_bfree) * sv.f_frsize
    diskutil_used = None
    p_info = m0.run_cmd(["diskutil", "info", mount_point], check=False)
    if p_info.returncode == 0:
        m = re.search(r"Volume Used Space:.*?\((\d+)\s+Bytes\)", p_info.stdout)
        if m:
            diskutil_used = int(m.group(1))
    return {
        "statvfs_bavail_bytes": bavail_bytes,
        "statvfs_used_bytes": used_statvfs,
        "diskutil_volume_used_bytes": diskutil_used,
    }


def _apfs_delta(before: Dict[str, Any], after: Dict[str, Any]) -> Dict[str, Any]:
    # Positive delta = disk space consumed (bavail dropped or Volume Used grew).
    d_bavail = before["statvfs_bavail_bytes"] - after["statvfs_bavail_bytes"]
    d_statvfs_used = after["statvfs_used_bytes"] - before["statvfs_used_bytes"]
    d_diskutil = None
    if before["diskutil_volume_used_bytes"] is not None and after["diskutil_volume_used_bytes"] is not None:
        d_diskutil = after["diskutil_volume_used_bytes"] - before["diskutil_volume_used_bytes"]
    return {
        "statvfs_bavail_consumed_bytes": d_bavail,
        "statvfs_bavail_consumed_mib": round(d_bavail / (1024 ** 2), 2),
        "statvfs_used_delta_bytes": d_statvfs_used,
        "statvfs_used_delta_mib": round(d_statvfs_used / (1024 ** 2), 2),
        "diskutil_volume_used_delta_bytes": d_diskutil,
        "diskutil_volume_used_delta_mib": round(d_diskutil / (1024 ** 2), 2) if d_diskutil is not None else None,
        "before": before,
        "after": after,
    }


def _read_uptime() -> Dict[str, Any]:
    txt = m0.run_cmd(["uptime"], check=False).stdout.strip()
    l1, l5, l15 = os.getloadavg()
    return {"uptime_raw": txt, "loadavg_1m": round(l1, 2), "loadavg_5m": round(l5, 2), "loadavg_15m": round(l15, 2)}


class ArmMonitor:
    """Background telemetry: disk0 iostat MB/s, process-tree RSS, loadavg, build_slot_leases."""

    def __init__(self, db_path: Optional[str] = None, tracked_pids_fn: Optional[Callable[[], List[int]]] = None):
        self.db_path = db_path
        self.tracked_pids_fn = tracked_pids_fn
        self._stop = threading.Event()
        self.iostat_proc: Optional[subprocess.Popen] = None
        self.iostat_disk0_mb_s: List[float] = []
        self.iostat_header: List[str] = []
        self.rss_samples_kb: List[int] = []
        self.loadavg_1m_samples: List[float] = []
        self.lease_samples: List[Dict[str, Any]] = []
        self.peak_active_leases: int = 0
        self.peak_sum_jobs_granted: int = 0
        self.pre_uptime: Dict[str, Any] = {}
        self.post_uptime: Dict[str, Any] = {}
        self._threads: List[threading.Thread] = []

    def _iostat_loop(self) -> None:
        try:
            proc = subprocess.Popen(
                ["iostat", "-d", "-w", "1"],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
            )
            self.iostat_proc = proc
            disk0_col_idx: Optional[int] = None
            skipped_boot_row = False
            assert proc.stdout is not None
            for line in proc.stdout:
                if self._stop.is_set():
                    break
                toks = line.split()
                if not toks:
                    continue
                if disk0_col_idx is None:
                    if "disk0" in toks:
                        self.iostat_header.append(line.strip())
                        disk0_group = toks.index("disk0")
                        disk0_col_idx = disk0_group * 3 + 2
                    continue
                if toks[0] == "KB/t":
                    self.iostat_header.append(line.strip())
                    continue
                if not skipped_boot_row:
                    # Skip first data row (average since boot on macOS iostat)
                    skipped_boot_row = True
                    continue
                if disk0_col_idx < len(toks):
                    try:
                        self.iostat_disk0_mb_s.append(float(toks[disk0_col_idx]))
                    except ValueError:
                        pass
        except Exception:
            pass
        finally:
            if self.iostat_proc is not None:
                try:
                    self.iostat_proc.terminate()
                    self.iostat_proc.wait(timeout=2)
                except Exception:
                    try:
                        self.iostat_proc.kill()
                    except Exception:
                        pass

    def _proc_and_load_loop(self) -> None:
        next_load = 0.0
        while not self._stop.is_set():
            now = time.monotonic()
            if now >= next_load:
                self.loadavg_1m_samples.append(round(os.getloadavg()[0], 2))
                next_load = now + 0.5
            if self.tracked_pids_fn is not None:
                roots = set(self.tracked_pids_fn())
                if roots:
                    try:
                        p = subprocess.run(
                            ["ps", "-axo", "pid,ppid,rss"],
                            stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL,
                            text=True,
                        )
                        children: Dict[int, List[int]] = {}
                        rss_map: Dict[int, int] = {}
                        for ln in p.stdout.splitlines()[1:]:
                            parts = ln.split()
                            if len(parts) != 3:
                                continue
                            try:
                                pid, ppid, rss = int(parts[0]), int(parts[1]), int(parts[2])
                            except ValueError:
                                continue
                            children.setdefault(ppid, []).append(pid)
                            rss_map[pid] = rss
                        seen = set()
                        stack = list(roots)
                        total_rss = 0
                        while stack:
                            cur = stack.pop()
                            if cur in seen:
                                continue
                            seen.add(cur)
                            total_rss += rss_map.get(cur, 0)
                            stack.extend(children.get(cur, []))
                        self.rss_samples_kb.append(total_rss)
                    except Exception:
                        pass
            self._stop.wait(0.25)

    def _lease_loop(self) -> None:
        if not self.db_path:
            return
        while not self._stop.is_set():
            try:
                if os.path.exists(self.db_path):
                    con = sqlite3.connect(self.db_path, timeout=0.5)
                    try:
                        con.execute("PRAGMA query_only = ON;")
                        rows = con.execute(
                            "SELECT slot_id, holder_pid, adapter, jobs_granted, command FROM build_slot_leases ORDER BY slot_id;"
                        ).fetchall()
                    finally:
                        con.close()
                    active = len(rows)
                    sum_jobs = sum(int(r[3]) for r in rows)
                    if active > self.peak_active_leases:
                        self.peak_active_leases = active
                    if sum_jobs > self.peak_sum_jobs_granted:
                        self.peak_sum_jobs_granted = sum_jobs
                    if active > 0 and len(self.lease_samples) < 40:
                        self.lease_samples.append({
                            "t": round(time.time(), 2),
                            "active": active,
                            "sum_jobs_granted": sum_jobs,
                            "rows": [
                                {"slot_id": r[0], "pid": r[1], "adapter": r[2], "jobs": r[3], "cmd": r[4][:60]}
                                for r in rows
                            ],
                        })
            except Exception:
                pass
            self._stop.wait(0.15)

    def __enter__(self) -> "ArmMonitor":
        self.pre_uptime = _read_uptime()
        t1 = threading.Thread(target=self._iostat_loop, daemon=True)
        t2 = threading.Thread(target=self._proc_and_load_loop, daemon=True)
        self._threads = [t1, t2]
        if self.db_path:
            self._threads.append(threading.Thread(target=self._lease_loop, daemon=True))
        for t in self._threads:
            t.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self._stop.set()
        if self.iostat_proc is not None:
            try:
                self.iostat_proc.terminate()
            except Exception:
                pass
        for t in self._threads:
            t.join(timeout=3)
        self.post_uptime = _read_uptime()

    def summary(self) -> Dict[str, Any]:
        io_s = self.iostat_disk0_mb_s
        return {
            "pre_uptime": self.pre_uptime,
            "post_uptime": self.post_uptime,
            "loadavg_1m_peak": max(self.loadavg_1m_samples) if self.loadavg_1m_samples else None,
            "loadavg_1m_samples_count": len(self.loadavg_1m_samples),
            "peak_aggregate_rss_mib": round(max(self.rss_samples_kb) / 1024.0, 2) if self.rss_samples_kb else None,
            "rss_samples_count": len(self.rss_samples_kb),
            "iostat_header": self.iostat_header,
            "iostat_disk0_mb_s_samples": io_s,
            "iostat_disk0_peak_mb_s": round(max(io_s), 2) if io_s else None,
            "iostat_disk0_mean_mb_s": round(statistics.fmean(io_s), 2) if io_s else None,
            "iostat_disk0_total_mb_approx": round(sum(io_s), 2) if io_s else None,
            "iostat_caveat": "macOS iostat -d reports disk-wide combined read+write MB/s for disk0 (not per-process write-only).",
            "peak_active_leases": self.peak_active_leases,
            "peak_sum_jobs_granted": self.peak_sum_jobs_granted,
            "lease_samples_count": len(self.lease_samples),
            "lease_samples_excerpt": self.lease_samples[:6],
        }


def _ccache_stats_json(ccache_dir: str) -> Dict[str, Any]:
    env = dict(os.environ)
    env["CCACHE_DIR"] = ccache_dir
    p = m0.run_cmd(["ccache", "--print-stats", "--format=json"], env=env, check=True)
    raw = json.loads(p.stdout)
    dh = int(raw.get("direct_cache_hit", 0))
    ph = int(raw.get("preprocessed_cache_hit", 0))
    miss = int(raw.get("cache_miss", 0))
    hits = dh + ph
    tot = hits + miss
    return {
        "direct_cache_hit": dh,
        "preprocessed_cache_hit": ph,
        "cache_hits": hits,
        "cache_misses": miss,
        "total_cacheable": tot,
        "hit_rate_pct": round(hits / tot * 100.0, 2) if tot > 0 else None,
        "cache_size_kib": int(raw.get("cache_size_kibibyte", 0)),
        "files_in_cache": int(raw.get("files_in_cache", 0)),
    }


def _ccache_zero(ccache_dir: str) -> None:
    env = dict(os.environ)
    env["CCACHE_DIR"] = ccache_dir
    m0.run_cmd(["ccache", "--zero-stats"], env=env, check=True)


def _git_init_and_commit(repo_dir: str, msg: str = "initial commit") -> str:
    env = dict(os.environ)
    env["GIT_AUTHOR_NAME"] = "MetaFS M2 Bench"
    env["GIT_AUTHOR_EMAIL"] = "bench@metafs.local"
    env["GIT_COMMITTER_NAME"] = "MetaFS M2 Bench"
    env["GIT_COMMITTER_EMAIL"] = "bench@metafs.local"
    m0.run_cmd(["git", "init", "-b", "main"], cwd=repo_dir, env=env)
    m0.run_cmd(["git", "add", "."], cwd=repo_dir, env=env)
    m0.run_cmd(["git", "commit", "-q", "-m", msg], cwd=repo_dir, env=env)
    return m0.run_cmd(["git", "rev-parse", "HEAD"], cwd=repo_dir, env=env).stdout.strip()


def _edit_cpp_tu(ws_dir: str, agent_idx: int) -> None:
    tu_path = os.path.join(ws_dir, "src", "tu_%02d.cpp" % agent_idx)
    with open(tu_path, "r") as f:
        txt = f.read()
    # Genuine code change (modifies constant) so ccache records 1 real miss per agent
    needle = "a.at(r, c) = (seed + r * %dULL" % (agent_idx + 5)
    repl = "a.at(r, c) = (seed + %dULL + r * %dULL" % (1000 + agent_idx, agent_idx + 5)
    if needle not in txt:
        raise RuntimeError("Expected needle not found in %s" % tu_path)
    with open(tu_path, "w") as f:
        f.write(txt.replace(needle, repl, 1))


def _run_parallel_subprocs(
    cmds: List[Tuple[str, List[str], str, Dict[str, str]]],
    mon: ArmMonitor,
    active_pids: List[int],
    pid_lock: threading.Lock,
) -> Tuple[float, List[Dict[str, Any]]]:
    def worker(item: Tuple[str, List[str], str, Dict[str, str]]) -> Dict[str, Any]:
        label, cmd, cwd, env = item
        t0 = time.perf_counter()
        proc = subprocess.Popen(
            cmd,
            cwd=cwd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        with pid_lock:
            active_pids.append(proc.pid)
        try:
            stdout, stderr = proc.communicate()
        finally:
            with pid_lock:
                if proc.pid in active_pids:
                    active_pids.remove(proc.pid)
        dt = (time.perf_counter() - t0) * 1000.0
        return {
            "label": label,
            "rc": proc.returncode,
            "elapsed_ms": round(dt, 2),
            "stdout_tail": stdout[-300:] if proc.returncode != 0 else "",
            "stderr_tail": stderr[-400:] if proc.returncode != 0 else "",
        }

    t_wall0 = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(cmds)) as ex:
        results = list(ex.map(worker, cmds))
    wall_ms = (time.perf_counter() - t_wall0) * 1000.0
    return wall_ms, results


def _agent_stats(results: List[Dict[str, Any]]) -> Dict[str, Any]:
    ms = [r["elapsed_ms"] for r in results]
    ok = sum(1 for r in results if r["rc"] == 0)
    return {
        "count": len(results),
        "ok": ok,
        "failed": len(results) - ok,
        "p50_ms": round(m0.percentile(ms, 50.0), 2),
        "p95_ms": round(m0.percentile(ms, 95.0), 2),
        "max_ms": round(max(ms), 2) if ms else 0.0,
        "min_ms": round(min(ms), 2) if ms else 0.0,
        "agents": results,
    }


def _check_remaining_leases(db_path: str) -> int:
    if not os.path.exists(db_path):
        return 0
    con = sqlite3.connect(db_path, timeout=2.0)
    try:
        con.execute("PRAGMA query_only = ON;")
        return int(con.execute("SELECT COUNT(*) FROM build_slot_leases;").fetchone()[0])
    finally:
        con.close()


def exp1_cpp_parallel(bin_path: str, base_dir: str) -> Dict[str, Any]:
    print("[Exp 1] 8-agent parallel C++ (25-TU template CMake+Ninja, clang++, ccache 4.14.4) ...", flush=True)
    exp_dir = os.path.join(base_dir, "exp1_cpp")
    m0.remove_tree(exp_dir)
    repo = os.path.join(exp_dir, "repo")
    os.makedirs(repo)
    m0._write_cpp_project(repo, num_tus=25)
    with open(os.path.join(repo, ".gitignore"), "w") as f:
        f.write("build/\n")
    _git_init_and_commit(repo, "exp1 25-TU cpp repo")

    out: Dict[str, Any] = {"num_agents": 8, "num_tus": 26}
    build_sh = (
        'cmake -S . -B build -G Ninja -DCMAKE_CXX_COMPILER=clang++ >/dev/null && '
        'cmake --build build'
    )

    # --- Arm A: Naive cp -R x8 + parallel cmake --build -j10 (no ccache, no slots) ---
    arm_a_root = os.path.join(exp_dir, "arm_a_workspaces")
    os.makedirs(arm_a_root)
    apfs_before = _apfs_space()
    t_prep0 = time.perf_counter()
    a_dirs = []
    for i in range(8):
        d = os.path.join(arm_a_root, "ws_%d" % i)
        m0.run_cmd(["/bin/cp", "-R", repo, d])
        _edit_cpp_tu(d, i)
        a_dirs.append(d)
    prep_a_ms = (time.perf_counter() - t_prep0) * 1000.0

    active_pids: List[int] = []
    pid_lock = threading.Lock()
    cmds_a = []
    for i, d in enumerate(a_dirs):
        e = dict(os.environ)
        e["CXXFLAGS"] = "-O2 -g"
        cmds_a.append((
            "agent_%d" % i,
            ["sh", "-c", 'cmake -S . -B build -G Ninja -DCMAKE_CXX_COMPILER=clang++ >/dev/null && cmake --build build -j10'],
            d,
            e,
        ))
    with ArmMonitor(None, lambda: list(active_pids)) as mon:
        wall_a_ms, res_a = _run_parallel_subprocs(cmds_a, mon, active_pids, pid_lock)
    apfs_after = _apfs_space()
    out["arm_a_naive"] = {
        "prep_cp_r_ms": round(prep_a_ms, 2),
        "build_wall_ms": round(wall_a_ms, 2),
        "total_wall_ms": round(prep_a_ms + wall_a_ms, 2),
        "agents": _agent_stats(res_a),
        "telemetry": mon.summary(),
        "apfs_delta": _apfs_delta(apfs_before, apfs_after),
    }
    print(
        "  Arm A (naive cp -R, -j10):     prep=%6.1fms  build=%7.1fms  p50=%7.1fms  p95=%7.1fms  rss=%.1fMiB  io_peak=%.1fMB/s  apfs=%.2fMiB"
        % (
            prep_a_ms, wall_a_ms,
            out["arm_a_naive"]["agents"]["p50_ms"],
            out["arm_a_naive"]["agents"]["p95_ms"],
            out["arm_a_naive"]["telemetry"]["peak_aggregate_rss_mib"] or 0,
            out["arm_a_naive"]["telemetry"]["iostat_disk0_peak_mb_s"] or 0,
            out["arm_a_naive"]["apfs_delta"]["statvfs_bavail_consumed_mib"],
        ),
        flush=True,
    )
    m0.remove_tree(arm_a_root)

    # --- Arms B & C: MetaFS CoW + ccache (--no-slot vs global build_slot_leases) ---
    for arm_key, label, exec_extra_args in [
        ("arm_b_cow_ccache_no_slot", "Arm B (CoW+ccache, --no-slot)", ["--no-slot", "--jobs", "10"]),
        ("arm_c_cow_ccache_slots", "Arm C (CoW+ccache, slots -j2)", ["--jobs", "2"]),
    ]:
        home = os.path.join(exp_dir, "home_" + arm_key)
        ws_root = os.path.join(exp_dir, "ws_" + arm_key)
        os.makedirs(home)
        os.makedirs(ws_root)
        run_metafs(bin_path, home, repo, ["init", "--adapters", "cpp", "--ws-root", ws_root, "--json"])
        ccache_dir = os.path.join(home, "cache", "ccache")
        db_path = os.path.join(home, "state.db")

        # Cold shared populate round (1 workspace)
        p_warm_create = run_metafs(bin_path, home, repo, ["create", "warm-seed", "--json"])
        t_pop0 = time.perf_counter()
        run_metafs(
            bin_path, home, repo,
            ["exec", "warm-seed", "--no-slot", "--jobs", "10", "--", "sh", "-c", build_sh],
            extra_env={"CXXFLAGS": "-O2 -g"},
        )
        pop_ms = (time.perf_counter() - t_pop0) * 1000.0
        pop_ccache = _ccache_stats_json(ccache_dir)
        run_metafs(bin_path, home, repo, ["rm", "warm-seed", "--force", "--json"])

        # Create 8 fresh workspaces and apply 8 distinct 1-TU edits
        apfs_before = _apfs_space()
        t_prep0 = time.perf_counter()
        ws_work_dirs = []
        for i in range(8):
            cp = run_metafs(bin_path, home, repo, ["create", "agent-%d" % i, "--json"])
            data = json.loads(cp.stdout)["data"]
            wd = data["work_path"]
            _edit_cpp_tu(wd, i)
            ws_work_dirs.append(wd)
        prep_ms = (time.perf_counter() - t_prep0) * 1000.0

        _ccache_zero(ccache_dir)
        active_pids = []
        cmds = []
        for i in range(8):
            cmds.append((
                "agent_%d" % i,
                [bin_path, "exec", "agent-%d" % i] + exec_extra_args + ["--", "sh", "-c", build_sh],
                repo,
                metafs_env(home, {"CXXFLAGS": "-O2 -g"}),
            ))
        with ArmMonitor(db_path, lambda: list(active_pids)) as mon:
            wall_ms, res = _run_parallel_subprocs(cmds, mon, active_pids, pid_lock)
        apfs_after = _apfs_space()
        cc_stats = _ccache_stats_json(ccache_dir)
        leaked_leases = _check_remaining_leases(db_path)

        out[arm_key] = {
            "cold_populate_wall_ms": round(pop_ms, 2),
            "cold_populate_ccache": pop_ccache,
            "prep_8x_create_ms": round(prep_ms, 2),
            "build_wall_ms": round(wall_ms, 2),
            "total_wall_ms": round(prep_ms + wall_ms, 2),
            "ccache_warm_8x": cc_stats,
            "leaked_leases_after": leaked_leases,
            "agents": _agent_stats(res),
            "telemetry": mon.summary(),
            "apfs_delta": _apfs_delta(apfs_before, apfs_after),
        }
        print(
            "  %-30s pop=%6.1fms  prep=%6.1fms  build=%7.1fms  p50=%7.1fms  hit=%s%% (%d/%d)  leases_peak=%d(jobs=%d)  leaked=%d  rss=%.1fMiB  apfs=%.2fMiB"
            % (
                label, pop_ms, prep_ms, wall_ms,
                out[arm_key]["agents"]["p50_ms"],
                cc_stats["hit_rate_pct"], cc_stats["cache_hits"], cc_stats["total_cacheable"],
                out[arm_key]["telemetry"]["peak_active_leases"],
                out[arm_key]["telemetry"]["peak_sum_jobs_granted"],
                leaked_leases,
                out[arm_key]["telemetry"]["peak_aggregate_rss_mib"] or 0,
                out[arm_key]["apfs_delta"]["statvfs_bavail_consumed_mib"],
            ),
            flush=True,
        )
        m0.remove_tree(ws_root)
        m0.remove_tree(home)

    m0.remove_tree(exp_dir)
    return out


def _link_cargo_registry_offline(metafs_home: str) -> None:
    """Create writable cargo-home/registry symlinking index/cache/src read-only from ~/.cargo."""
    src_reg = os.path.join(os.path.expanduser("~"), ".cargo", "registry")
    dst_reg = os.path.join(metafs_home, "cache", "cargo-home", "registry")
    os.makedirs(dst_reg, exist_ok=True)
    for sub in ("index", "cache", "src"):
        sp = os.path.join(src_reg, sub)
        dp = os.path.join(dst_reg, sub)
        if os.path.exists(sp) and not os.path.lexists(dp):
            os.symlink(sp, dp)


def _strip_incremental(target_dir: str) -> Dict[str, int]:
    removed_dirs = 0
    removed_bytes = 0
    for root, dirs, _ in os.walk(target_dir, topdown=True):
        if "incremental" in dirs:
            inc = os.path.join(root, "incremental")
            _, logical, _ = m0.dir_logical_and_alloc_bytes(inc)
            shutil.rmtree(inc)
            removed_dirs += 1
            removed_bytes += logical
            dirs.remove("incremental")
    return {"removed_dirs": removed_dirs, "removed_bytes": removed_bytes}


def _parse_cargo_fresh_stdout(stdout: str) -> Dict[str, Any]:
    arts = []
    for line in stdout.splitlines():
        if '"compiler-artifact"' not in line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        tgt = obj.get("target", {})
        arts.append({
            "name": tgt.get("name", ""),
            "kind": tgt.get("kind", []),
            "fresh": bool(obj.get("fresh", False)),
            "is_registry": "registry+" in obj.get("package_id", ""),
        })
    fresh = sum(1 for a in arts if a["fresh"])
    total = len(arts)
    reg = [a for a in arts if a["is_registry"]]
    reg_fresh = sum(1 for a in reg if a["fresh"])
    return {
        "total": total,
        "fresh": fresh,
        "recompiled": total - fresh,
        "fresh_pct": round(fresh / total * 100.0, 2) if total else None,
        "registry_total": len(reg),
        "registry_fresh": reg_fresh,
    }


def _write_serde_fixture(repo_dir: str, print_tag: str = "EXP2_OK") -> None:
    os.makedirs(os.path.join(repo_dir, "src"), exist_ok=True)
    with open(os.path.join(repo_dir, ".gitignore"), "w") as f:
        f.write("target/\n")
    with open(os.path.join(repo_dir, "Cargo.toml"), "w") as f:
        # serde 1.0.229 is yanked in local crates.io index; 1.0.228 is cached & unyanked.
        f.write(
            '[package]\nname = "metafs_exp2_rust"\nversion = "0.1.0"\nedition = "2021"\n\n'
            '[dependencies]\n'
            'serde = { version = "=1.0.228", features = ["derive"] }\n'
            'serde_json = "=1.0.151"\n'
        )
    with open(os.path.join(repo_dir, "src", "main.rs"), "w") as f:
        f.write(
            """use serde::{Deserialize, Serialize};

#[derive(Debug, Serialize, Deserialize)]
struct Record {
    id: u64,
    tag: String,
    vals: Vec<i32>,
}

fn main() {
    let r = Record { id: 7, tag: "%s".into(), vals: vec![1, 2, 3] };
    let s = serde_json::to_string(&r).unwrap();
    let r2: Record = serde_json::from_str(&s).unwrap();
    println!("{} {}", r2.tag, s);
}
"""
            % print_tag
        )


def exp2a_rust_parallel(bin_path: str, base_dir: str) -> Dict[str, Any]:
    print("[Exp 2a] 8-agent parallel Rust (serde 1.0.228 + serde_json 1.0.151, offline) ...", flush=True)
    exp_dir = os.path.join(base_dir, "exp2a_rust")
    m0.remove_tree(exp_dir)
    repo = os.path.join(exp_dir, "repo")
    _write_serde_fixture(repo, "EXP2_SEED")
    # Generate Cargo.lock cleanly offline first before committing so warm key matches!
    m0.run_cmd(["cargo", "generate-lockfile", "--offline"], cwd=repo)
    _git_init_and_commit(repo, "exp2a serde fixture")

    cfg_path = os.path.join(exp_dir, "warm_cfg.json")
    with open(cfg_path, "w") as f:
        json.dump({"version": 1, "adapters": {"enabled": ["rust"], "rust": {"warm_target_cow": True}}}, f)

    rustc_ver = m0.run_cmd(["rustc", "--version"]).stdout.strip()
    b0_tree = m0.run_cmd(["git", "-C", repo, "rev-parse", "HEAD^{tree}"]).stdout.strip()
    lock_bytes = open(os.path.join(repo, "Cargo.lock"), "rb").read()
    warm_key = compute_rust_warm_key(b0_tree.encode(), lock_bytes, rustc_ver.encode())

    out: Dict[str, Any] = {
        "fixture": "serde=1.0.228(derive)+serde_json=1.0.151",
        "rustc_version": rustc_ver,
        "b0_tree_sha": b0_tree,
        "warm_key": warm_key,
    }

    # 1. Cold naive: 8 parallel fresh cargo build --offline, distinct CARGO_TARGET_DIR
    naive_root = os.path.join(exp_dir, "naive_ws")
    os.makedirs(naive_root)
    apfs_before = _apfs_space()
    t_prep0 = time.perf_counter()
    n_dirs = []
    for i in range(8):
        d = os.path.join(naive_root, "ws_%d" % i)
        m0.run_cmd(["/bin/cp", "-R", repo, d])
        mp = os.path.join(d, "src", "main.rs")
        txt = open(mp).read().replace("id: 7", "id: %d" % (100 + i))
        open(mp, "w").write(txt)
        n_dirs.append(d)
    prep_n_ms = (time.perf_counter() - t_prep0) * 1000.0

    active_pids: List[int] = []
    pid_lock = threading.Lock()
    cmds_n = []
    for i, d in enumerate(n_dirs):
        e = dict(os.environ)
        e["CARGO_INCREMENTAL"] = "0"
        e["CARGO_TARGET_DIR"] = os.path.join(d, "target")
        e.pop("RUSTC_WRAPPER", None)
        cmds_n.append(("agent_%d" % i, ["cargo", "build", "--offline", "--message-format=json"], d, e))
    with ArmMonitor(None, lambda: list(active_pids)) as mon:
        wall_n_ms, res_n = _run_parallel_subprocs(cmds_n, mon, active_pids, pid_lock)
    apfs_after = _apfs_space()
    out["arm_cold_naive"] = {
        "prep_cp_r_ms": round(prep_n_ms, 2),
        "build_wall_ms": round(wall_n_ms, 2),
        "total_wall_ms": round(prep_n_ms + wall_n_ms, 2),
        "agents": _agent_stats(res_n),
        "telemetry": mon.summary(),
        "apfs_delta": _apfs_delta(apfs_before, apfs_after),
    }
    print(
        "  Rust cold naive (8x):          prep=%6.1fms  build=%7.1fms  p50=%7.1fms  rss=%.1fMiB  io_peak=%.1fMB/s  apfs=%.2fMiB"
        % (
            prep_n_ms, wall_n_ms, out["arm_cold_naive"]["agents"]["p50_ms"],
            out["arm_cold_naive"]["telemetry"]["peak_aggregate_rss_mib"] or 0,
            out["arm_cold_naive"]["telemetry"]["iostat_disk0_peak_mb_s"] or 0,
            out["arm_cold_naive"]["apfs_delta"]["statvfs_bavail_consumed_mib"],
        ),
        flush=True,
    )
    m0.remove_tree(naive_root)

    # 2. Pre-warm golden target (without remap flags) & strip incremental/
    home = os.path.join(exp_dir, "home_warm")
    ws_root = os.path.join(exp_dir, "ws_warm")
    os.makedirs(home)
    os.makedirs(ws_root)
    _link_cargo_registry_offline(home)
    run_metafs(bin_path, home, repo, ["init", "--adapters", "rust", "--ws-root", ws_root, "--json"])

    seed_src = os.path.join(exp_dir, "seed_build")
    m0.clone_dir_shortcircuit(repo, seed_src, {".git"})
    seed_env = dict(os.environ)
    seed_env["CARGO_INCREMENTAL"] = "0"
    seed_env["CARGO_TARGET_DIR"] = os.path.join(seed_src, "target")
    seed_env.pop("RUSTC_WRAPPER", None)
    t_seed0 = time.perf_counter()
    m0.run_cmd(["cargo", "build", "--offline"], cwd=seed_src, env=seed_env)
    seed_build_ms = (time.perf_counter() - t_seed0) * 1000.0
    stripped = _strip_incremental(os.path.join(seed_src, "target"))
    warm_dst_parent = os.path.join(home, "cache", "rust-warm-target", warm_key)
    os.makedirs(warm_dst_parent, exist_ok=True)
    warm_dst = os.path.join(warm_dst_parent, "target")
    m0.clonefile(os.path.join(seed_src, "target"), warm_dst, m0.CLONE_NOFOLLOW)
    _, warm_logical, _ = m0.dir_logical_and_alloc_bytes(warm_dst)
    warm_du = m0.dir_du_kb(warm_dst) * 1024
    m0.remove_tree(seed_src)

    # 3. Create 8 workspaces via real `metafs create --config warm_cfg.json` & verify warm key hit!
    apfs_before_create = _apfs_space()
    create_times = []
    create_warnings = []
    work_dirs = []
    target_seeded_count = 0
    for i in range(8):
        t0 = time.perf_counter()
        cp = run_metafs(bin_path, home, repo, ["create", "ws-%d" % i, "--config", cfg_path, "--json"])
        create_times.append((time.perf_counter() - t0) * 1000.0)
        parsed = json.loads(cp.stdout)
        create_warnings.extend(parsed.get("warnings", []))
        wd = parsed["data"]["work_path"]
        if os.path.isdir(os.path.join(wd, "target")):
            target_seeded_count += 1
        work_dirs.append(wd)
    apfs_after_create = _apfs_space()

    # Honest probe of unmodified `metafs exec` on unedited ws-0 (exposes exec_env.zig:285 + rust.zig:68-71!)
    env_probe_p = run_metafs(bin_path, home, repo, ["env", "ws-0", "--json"])
    env_probe_json = json.loads(env_probe_p.stdout)
    exec_probe_p = run_metafs(
        bin_path, home, repo,
        ["exec", "ws-0", "--no-slot", "--", "cargo", "build", "--offline", "--message-format=json"],
    )
    exec_probe_fresh = _parse_cargo_fresh_stdout(exec_probe_p.stdout)

    # Also test exact bug isolation: direct `cargo build` WITH `--remap-path-prefix` on fresh unedited ws-1
    # (simulates rust.zig:68-71 even after exec_env.zig:285 is fixed!)
    remap_env = dict(os.environ)
    remap_env["CARGO_INCREMENTAL"] = "0"
    remap_env["CARGO_TARGET_DIR"] = os.path.join(work_dirs[1], "target")
    remap_env["CARGO_ENCODED_RUSTFLAGS"] = "--remap-path-prefix=%s=/metafs/ws" % work_dirs[1]
    remap_env.pop("RUSTC_WRAPPER", None)
    t_rm0 = time.perf_counter()
    remap_p = m0.run_cmd(["cargo", "build", "--offline", "--message-format=json"], cwd=work_dirs[1], env=remap_env)
    remap_ms = (time.perf_counter() - t_rm0) * 1000.0
    remap_fresh = _parse_cargo_fresh_stdout(remap_p.stdout)

    # Recreate ws-0..ws-7 clean for apples-to-apples warm_target_cow measurement WITHOUT remap flag
    for i in range(8):
        run_metafs(bin_path, home, repo, ["rm", "ws-%d" % i, "--force", "--json"])
    work_dirs = []
    create_times_clean = []
    apfs_before_cow = _apfs_space()
    for i in range(8):
        t0 = time.perf_counter()
        cp = run_metafs(bin_path, home, repo, ["create", "ws-%d" % i, "--config", cfg_path, "--json"])
        create_times_clean.append((time.perf_counter() - t0) * 1000.0)
        wd = json.loads(cp.stdout)["data"]["work_path"]
        work_dirs.append(wd)

    # Check 1 unedited clean workspace first (expect 18/18 fresh)
    clean_e = dict(os.environ)
    clean_e["CARGO_INCREMENTAL"] = "0"
    clean_e["CARGO_TARGET_DIR"] = os.path.join(work_dirs[0], "target")
    clean_e.pop("RUSTC_WRAPPER", None)
    clean_e.pop("CARGO_ENCODED_RUSTFLAGS", None)
    t_c0 = time.perf_counter()
    cp_clean = m0.run_cmd(["cargo", "build", "--offline", "--message-format=json"], cwd=work_dirs[0], env=clean_e)
    clean_single_ms = (time.perf_counter() - t_c0) * 1000.0
    clean_single_fresh = _parse_cargo_fresh_stdout(cp_clean.stdout)

    # Now make 8 distinct 1-line edits in src/main.rs and run 8 parallel warm builds (no remap)
    for i, wd in enumerate(work_dirs):
        mp = os.path.join(wd, "src", "main.rs")
        txt = open(mp).read().replace("id: 7", "id: %d" % (200 + i))
        open(mp, "w").write(txt)
    active_pids = []
    cmds_w = []
    fresh_counts = []
    for i, wd in enumerate(work_dirs):
        e = dict(os.environ)
        e["CARGO_INCREMENTAL"] = "0"
        e["CARGO_TARGET_DIR"] = os.path.join(wd, "target")
        e.pop("RUSTC_WRAPPER", None)
        e.pop("CARGO_ENCODED_RUSTFLAGS", None)
        cmds_w.append(("agent_%d" % i, ["cargo", "build", "--offline", "--message-format=json"], wd, e))

    # Capture stdout for fresh counts cleanly
    def worker_cap(item):
        lbl, cmd, cwd, env = item
        t0 = time.perf_counter()
        proc = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        with pid_lock:
            active_pids.append(proc.pid)
        try:
            so, se = proc.communicate()
        finally:
            with pid_lock:
                if proc.pid in active_pids:
                    active_pids.remove(proc.pid)
        dt = (time.perf_counter() - t0) * 1000.0
        return {
            "label": lbl, "rc": proc.returncode, "elapsed_ms": round(dt, 2),
            "fresh_info": _parse_cargo_fresh_stdout(so) if proc.returncode == 0 else None,
            "stderr_tail": se[-400:] if proc.returncode != 0 else "",
        }

    with ArmMonitor(None, lambda: list(active_pids)) as mon_w:
        tw0 = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
            res_w = list(ex.map(worker_cap, cmds_w))
        wall_w_ms = (time.perf_counter() - tw0) * 1000.0
    apfs_after_cow = _apfs_space()

    out["warm_seed"] = {
        "build_ms": round(seed_build_ms, 2),
        "incremental_stripped": stripped,
        "logical_bytes": warm_logical,
        "du_bytes": warm_du,
        "du_mib": round(warm_du / (1024 ** 2), 2),
        "target_seeded_count": target_seeded_count,
        "create_warnings": create_warnings,
        "create_latency_ms": m0.summarize_ms(create_times_clean),
        "apfs_delta_8x_create_only": _apfs_delta(apfs_before_create, apfs_after_create),
    }
    out["metafs_bugs_observed"] = {
        "exec_env_external_config_ignored": {
            "detail": "src/cli/exec_env.zig:285 calls loadMetafsConfig(..., null), ignoring --config passed to create; cmdEnv/cmdExec ran with warm_target_cow=false",
            "env_warnings": env_probe_json.get("warnings", []),
            "injected_rustc_wrapper": env_probe_json.get("data", {}).get("env", {}).get("RUSTC_WRAPPER"),
            "injected_remap_flag": env_probe_json.get("data", {}).get("env", {}).get("CARGO_ENCODED_RUSTFLAGS"),
            "unedited_ws0_exec_fresh": exec_probe_fresh,
        },
        "rust_adapter_remap_invalidates_warm_target": {
            "detail": "src/adapter/rust.zig:68-71 unconditionally appends --remap-path-prefix=<work_dir>=/metafs/ws even when warm_target_cow=true",
            "unedited_ws1_with_remap_ms": round(remap_ms, 2),
            "unedited_ws1_with_remap_fresh": remap_fresh,
        },
    }
    out["arm_warm_target_cow_no_remap"] = {
        "single_clean_unedited_ms": round(clean_single_ms, 2),
        "single_clean_unedited_fresh": clean_single_fresh,
        "prep_8x_create_ms": round(sum(create_times_clean), 2),
        "build_wall_ms": round(wall_w_ms, 2),
        "total_wall_ms": round(sum(create_times_clean) + wall_w_ms, 2),
        "speedup_vs_cold_naive_build_x": round(wall_n_ms / wall_w_ms, 2) if wall_w_ms > 0 else None,
        "agents": _agent_stats(res_w),
        "telemetry": mon_w.summary(),
        "apfs_delta": _apfs_delta(apfs_before_cow, apfs_after_cow),
    }
    print(
        "  Rust warm CoW (no remap, 8x):  seed=%.1fMiB  create_med=%.1fms  clean=%d/%d(%.1fms)  8x_edit=%7.1fms (%.2fx)  fresh=%d/%d  apfs=%.2fMiB"
        % (
            warm_du / (1024 ** 2),
            out["warm_seed"]["create_latency_ms"]["median_ms"],
            clean_single_fresh["fresh"], clean_single_fresh["total"], clean_single_ms,
            wall_w_ms,
            out["arm_warm_target_cow_no_remap"]["speedup_vs_cold_naive_build_x"] or 0,
            res_w[0]["fresh_info"]["fresh"] if res_w[0]["fresh_info"] else -1,
            res_w[0]["fresh_info"]["total"] if res_w[0]["fresh_info"] else -1,
            out["arm_warm_target_cow_no_remap"]["apfs_delta"]["statvfs_bavail_consumed_mib"],
        ),
        flush=True,
    )
    print(
        "  Rust BUG PROOF: exec_probe wrapper=%s fresh=%d/%d | remap_flag fresh=%d/%d (%.1fms)"
        % (
            out["metafs_bugs_observed"]["exec_env_external_config_ignored"]["injected_rustc_wrapper"],
            exec_probe_fresh["fresh"], exec_probe_fresh["total"],
            remap_fresh["fresh"], remap_fresh["total"], remap_ms,
        ),
        flush=True,
    )

    m0.remove_tree(exp_dir)
    return out


def exp2b_anti_stale_regression(bin_path: str, base_dir: str) -> Dict[str, Any]:
    print("[Exp 2b] Stale-binary mtime hazard regression proof (Tree X T1 vs Tree Y T1-120s) ...", flush=True)
    exp_dir = os.path.join(base_dir, "exp2b_stale")
    m0.remove_tree(exp_dir)
    repo_x = os.path.join(exp_dir, "repo_x")
    repo_y = os.path.join(exp_dir, "repo_y")
    _write_serde_fixture(repo_x, "TREE_X_OLD")
    m0.run_cmd(["cargo", "generate-lockfile", "--offline"], cwd=repo_x)
    _git_init_and_commit(repo_x, "tree X")

    # Build Tree X warm target at timestamp T1
    env_x = dict(os.environ)
    env_x["CARGO_INCREMENTAL"] = "0"
    env_x["CARGO_TARGET_DIR"] = os.path.join(repo_x, "target")
    env_x.pop("RUSTC_WRAPPER", None)
    m0.run_cmd(["cargo", "build", "--offline"], cwd=repo_x, env=env_x)
    t1 = time.time()
    _strip_incremental(os.path.join(repo_x, "target"))
    out_x = m0.run_cmd([os.path.join(repo_x, "target", "debug", "metafs_exp2_rust")]).stdout.strip()

    # Prepare Tree Y printing TREE_Y_NEW with src/main.rs mtime = T1 - 120s
    m0.clone_dir_shortcircuit(repo_x, repo_y, {".git", "target"})
    ymp = os.path.join(repo_y, "src", "main.rs")
    with open(ymp, "r") as f:
        ytxt = f.read()
    with open(ymp, "w") as f:
        f.write(ytxt.replace("TREE_X_OLD", "TREE_Y_NEW"))
    os.utime(ymp, (t1 - 120.0, t1 - 120.0))
    y_mtime_set = os.stat(ymp).st_mtime
    _git_init_and_commit(repo_y, "tree Y backdated")

    # Arm 1: Raw unguarded clonefile of Tree X target/ onto Tree Y
    raw_y = os.path.join(exp_dir, "raw_y")
    m0.clone_dir_shortcircuit(repo_x, raw_y, {".git", "target"})
    with open(os.path.join(raw_y, "src", "main.rs"), "w") as f:
        f.write(ytxt.replace("TREE_X_OLD", "TREE_Y_NEW"))
    os.utime(os.path.join(raw_y, "src", "main.rs"), (t1 - 120.0, t1 - 120.0))
    m0.clonefile(os.path.join(repo_x, "target"), os.path.join(raw_y, "target"), m0.CLONE_NOFOLLOW)
    raw_env = dict(os.environ)
    raw_env["CARGO_INCREMENTAL"] = "0"
    raw_env["CARGO_TARGET_DIR"] = os.path.join(raw_y, "target")
    raw_env.pop("RUSTC_WRAPPER", None)
    raw_build = m0.run_cmd(["cargo", "build", "--offline", "--message-format=json"], cwd=raw_y, env=raw_env)
    raw_fresh = _parse_cargo_fresh_stdout(raw_build.stdout)
    raw_stdout = m0.run_cmd([os.path.join(raw_y, "target", "debug", "metafs_exp2_rust")]).stdout.strip()

    # Arm 2: Guarded MetaFS (stores Tree X warm target under key_X, creates ws on Tree Y -> key_Y mismatch!)
    home = os.path.join(exp_dir, "home_guard")
    ws_root = os.path.join(exp_dir, "ws_guard")
    os.makedirs(home)
    os.makedirs(ws_root)
    _link_cargo_registry_offline(home)
    cfg_path = os.path.join(exp_dir, "warm_cfg.json")
    with open(cfg_path, "w") as f:
        json.dump({"version": 1, "adapters": {"enabled": ["rust"], "rust": {"warm_target_cow": True}}}, f)

    rustc_ver = m0.run_cmd(["rustc", "--version"]).stdout.strip()
    tree_x = m0.run_cmd(["git", "-C", repo_x, "rev-parse", "HEAD^{tree}"]).stdout.strip()
    tree_y = m0.run_cmd(["git", "-C", repo_y, "rev-parse", "HEAD^{tree}"]).stdout.strip()
    lock_x = open(os.path.join(repo_x, "Cargo.lock"), "rb").read()
    lock_y = open(os.path.join(repo_y, "Cargo.lock"), "rb").read()
    key_x = compute_rust_warm_key(tree_x.encode(), lock_x, rustc_ver.encode())
    key_y = compute_rust_warm_key(tree_y.encode(), lock_y, rustc_ver.encode())

    kx_parent = os.path.join(home, "cache", "rust-warm-target", key_x)
    os.makedirs(kx_parent, exist_ok=True)
    m0.clonefile(os.path.join(repo_x, "target"), os.path.join(kx_parent, "target"), m0.CLONE_NOFOLLOW)

    run_metafs(bin_path, home, repo_y, ["init", "--adapters", "rust", "--ws-root", ws_root, "--json"])
    cp = run_metafs(bin_path, home, repo_y, ["create", "ws-y", "--config", cfg_path, "--json"])
    cp_json = json.loads(cp.stdout)
    ws_y_work = cp_json["data"]["work_path"]
    ws_y_target_exists_after_create = os.path.exists(os.path.join(ws_y_work, "target"))
    ws_y_mtime = os.stat(os.path.join(ws_y_work, "src", "main.rs")).st_mtime

    m0.run_cmd(
        [bin_path, "exec", "ws-y", "--no-slot", "--", "cargo", "build", "--offline"],
        cwd=repo_y,
        env=metafs_env(home),
    )
    guarded_stdout = m0.run_cmd([os.path.join(ws_y_work, "target", "debug", "metafs_exp2_rust")]).stdout.strip()

    res = {
        "t1_epoch_s": round(t1, 3),
        "tree_y_main_rs_mtime_s": round(y_mtime_set, 3),
        "ws_y_cloned_main_rs_mtime_s": round(ws_y_mtime, 3),
        "tree_x_stdout": out_x,
        "key_x": key_x,
        "key_y": key_y,
        "keys_differ": key_x != key_y,
        "raw_unguarded_clonefile": {
            "fresh_info": raw_fresh,
            "binary_stdout": raw_stdout,
            "stale_hazard_reproduced": "TREE_X_OLD" in raw_stdout,
        },
        "guarded_metafs": {
            "create_warnings": cp_json.get("warnings", []),
            "target_seeded_after_create": ws_y_target_exists_after_create,
            "binary_stdout": guarded_stdout,
            "is_fresh_tree_y": "TREE_Y_NEW" in guarded_stdout,
        },
    }
    print(
        "  Raw unguarded: stale=%s stdout=%r | Guarded MetaFS: seeded=%s fresh_Y=%s warnings=%s stdout=%r"
        % (
            res["raw_unguarded_clonefile"]["stale_hazard_reproduced"], raw_stdout,
            ws_y_target_exists_after_create, res["guarded_metafs"]["is_fresh_tree_y"],
            cp_json.get("warnings", []), guarded_stdout,
        ),
        flush=True,
    )
    m0.remove_tree(exp_dir)
    return res


def _dogfood_snapshot() -> Dict[str, Any]:
    head = m0.run_cmd(["git", "-C", DOGFOOD_REPO, "rev-parse", "HEAD"]).stdout.strip()
    status = m0.run_cmd(["git", "-C", DOGFOOD_REPO, "status", "--short"]).stdout.strip()
    refs = m0.run_cmd(["git", "-C", DOGFOOD_REPO, "for-each-ref", "refs/metafs"]).stdout.strip()
    entries = sorted(os.listdir(DOGFOOD_REPO))
    return {"head": head, "status_short": status, "refs_metafs": refs, "top_level_entries": entries}


def exp3_dogfood(
    bin_path: str,
    base_dir: str,
    extra_excludes: Optional[Sequence[str]] = None,
) -> Dict[str, Any]:
    if not DOGFOOD_REPO:
        print("[Exp 3] Skipping external dogfooding: METAFS_DOGFOOD_REPO is unset.", flush=True)
        return {"skipped": True, "reason": "METAFS_DOGFOOD_REPO is unset"}
    print("[Exp 3] External repo (%s) 8-agent zero-pollution dogfooding ..." % DOGFOOD_REPO, flush=True)
    pre = _dogfood_snapshot()
    if (DOGFOOD_EXPECTED_HEAD and pre["head"] != DOGFOOD_EXPECTED_HEAD) or pre["status_short"] != "" or pre["refs_metafs"] != "":
        raise RuntimeError("dogfood repo pre-flight check failed: %s" % json.dumps(pre))

    excludes = list(extra_excludes) if extra_excludes is not None else list(DOGFOOD_EXCLUDES)
    excl_args: List[str] = []
    for pat in excludes:
        excl_args.extend(["--exclude", pat])

    m0.remove_tree(DOGFOOD_HOME)
    m0.remove_tree(DOGFOOD_WS_ROOT)
    os.makedirs(DOGFOOD_HOME, exist_ok=True)
    os.makedirs(DOGFOOD_WS_ROOT, exist_ok=True)
    cfg_path = os.path.join(base_dir, "dogfood_cfg.json")
    with open(cfg_path, "w") as f:
        json.dump({
            "version": 1,
            "adapters": {"enabled": ["zig"]},
            "paths": {"seed_include": ["build/"]},
        }, f)

    out: Dict[str, Any] = {
        "pre_flight": pre,
        "excludes": excludes,
        "config_workaround": "paths.seed_include=['build/'] works around src/cli/commands.zig:287-297 unconditionally applying git.default_ephemeral_patterns ('build/') even when enabled_adapters=['zig']",
        "step_probed": None,
    }
    created_ws: List[str] = []
    db_path = os.path.join(DOGFOOD_HOME, "state.db")

    try:
        # 1. init (must write zero files into dogfood repo)
        t0 = time.perf_counter()
        p_init = run_metafs(
            bin_path, DOGFOOD_HOME, DOGFOOD_REPO,
            ["init", "--adapters", "zig", "--ws-root", DOGFOOD_WS_ROOT] + excl_args + ["--json"],
        )
        init_ms = (time.perf_counter() - t0) * 1000.0
        post_init_entries = sorted(os.listdir(DOGFOOD_REPO))
        out["init"] = {
            "elapsed_ms": round(init_ms, 2),
            "json": json.loads(p_init.stdout),
            "dogfood_top_level_unchanged": post_init_entries == pre["top_level_entries"],
        }

        # 2. 8 parallel metafs create ws-0..ws-7 with excludes
        apfs_before = _apfs_space()
        def create_one(i: int) -> Dict[str, Any]:
            name = "ws-%d" % i
            tc0 = time.perf_counter()
            p = run_metafs(
                bin_path, DOGFOOD_HOME, DOGFOOD_REPO,
                ["create", name] + excl_args + ["--config", cfg_path, "--json"],
                check=False,
            )
            dt = (time.perf_counter() - tc0) * 1000.0
            parsed = json.loads(p.stdout) if p.stdout.strip().startswith("{") else None
            wd = parsed["data"]["work_path"] if (parsed and parsed.get("ok")) else None
            return {
                "name": name, "rc": p.returncode, "elapsed_ms": round(dt, 2),
                "work_path": wd,
                "excluded_ok": (
                    wd is not None
                    and not os.path.exists(os.path.join(wd, ".git"))
                    and not os.path.exists(os.path.join(wd, ".zig-cache"))
                    and not os.path.exists(os.path.join(wd, ".claude"))
                    and all(not os.path.exists(os.path.join(wd, pat)) for pat in excludes)
                ),
                "stderr_tail": p.stderr[-300:] if p.returncode != 0 else "",
                "stdout_tail": p.stdout[-300:] if p.returncode != 0 else "",
            }

        tc_wall0 = time.perf_counter()
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
            create_res = list(ex.map(create_one, range(8)))
        create_wall_ms = (time.perf_counter() - tc_wall0) * 1000.0
        apfs_after = _apfs_space()
        for r in create_res:
            if r["rc"] == 0:
                created_ws.append(r["name"])
        create_ms_list = [r["elapsed_ms"] for r in create_res]
        out["create_8x"] = {
            "wall_ms": round(create_wall_ms, 2),
            "ok_count": len(created_ws),
            "failed_count": 8 - len(created_ws),
            "p50_ms": round(m0.percentile(create_ms_list, 50.0), 2),
            "p95_ms": round(m0.percentile(create_ms_list, 95.0), 2),
            "max_ms": round(max(create_ms_list), 2),
            "all_excluded_ok": all(r["excluded_ok"] for r in create_res),
            "apfs_delta": _apfs_delta(apfs_before, apfs_after),
            "agents": create_res,
        }
        print(
            "  dogfood repo 8x create: ok=%d/8  wall=%7.1fms  p50=%7.1fms  p95=%7.1fms  excl_ok=%s  apfs=%.2fMiB"
            % (
                len(created_ws), create_wall_ms, out["create_8x"]["p50_ms"],
                out["create_8x"]["p95_ms"], out["create_8x"]["all_excluded_ok"],
                out["create_8x"]["apfs_delta"]["statvfs_bavail_consumed_mib"],
            ),
            flush=True,
        )

        # Fail closed if create didn't yield ws-0
        if "ws-0" not in created_ws:
            out["probe_skipped"] = "ws-0 creation failed"
            return out

        work_map = {r["name"]: r["work_path"] for r in create_res if r["rc"] == 0}

        # 3. Solo probe on ws-0 using configured METAFS_DOGFOOD_BUILD_CMD
        probes = []
        chosen_step = None
        chosen_src_rel = None
        build_tokens = DOGFOOD_BUILD_CMD.split()
        default_step = build_tokens[2] if len(build_tokens) > 2 else ""
        for step, src_rel, bin_name in [
            (default_step, DOGFOOD_EDIT_FILE, ""),
        ]:
            tp0 = time.perf_counter()
            p_solo = run_metafs(
                bin_path, DOGFOOD_HOME, DOGFOOD_REPO,
                ["exec", "ws-0", "--jobs", "2", "--"] + DOGFOOD_BUILD_CMD.split(),
                check=False,
            )
            solo_ms = (time.perf_counter() - tp0) * 1000.0
            out_bin = os.path.join(work_map["ws-0"], "zig-out", "bin", bin_name) if bin_name else ""
            zc_bytes = m0.dir_du_kb(os.path.join(work_map["ws-0"], ".zig-cache")) * 1024 if os.path.isdir(os.path.join(work_map["ws-0"], ".zig-cache")) else 0
            probes.append({
                "step": step,
                "rc": p_solo.returncode,
                "elapsed_ms": round(solo_ms, 2),
                "output_bin_exists": bool(out_bin and os.path.isfile(out_bin)),
                "output_bin_bytes": os.path.getsize(out_bin) if (out_bin and os.path.isfile(out_bin)) else 0,
                "ws0_zig_cache_du_bytes": zc_bytes,
                "stderr_tail": p_solo.stderr[-600:],
            })
            print("  dogfood repo solo probe %-15s rc=%d  time=%7.1fms  bin_exists=%s  zig_cache=%.1fMiB" % (
                step, p_solo.returncode, solo_ms, os.path.isfile(out_bin), zc_bytes / (1024 ** 2)
            ), flush=True)
            if p_solo.returncode == 0 and os.path.isfile(out_bin):
                chosen_step = step
                chosen_src_rel = src_rel
                chosen_bin_name = bin_name
                solo_baseline_ms = solo_ms
                break

        out["solo_probes"] = probes
        out["step_probed"] = chosen_step

        if chosen_step and chosen_src_rel and len(created_ws) == 8:
            # 4. 8 distinct harmless edits inside ws-0..ws-7/work/ + 8 parallel exec --jobs 2
            orig_src_contents = {}
            for i in range(8):
                wn = "ws-%d" % i
                sp = os.path.join(work_map[wn], chosen_src_rel)
                with open(sp, "r") as f:
                    orig = f.read()
                orig_src_contents[wn] = orig
                with open(sp, "w") as f:
                    f.write(orig + "\n// metafs-m2-dogfood agent %d\n" % i)

            apfs_b_exec = _apfs_space()
            active_pids: List[int] = []
            pid_lock = threading.Lock()
            cmds_e = [
                ("ws-%d" % i, [bin_path, "exec", "ws-%d" % i, "--jobs", "2", "--", "zig", "build", chosen_step],
                 DOGFOOD_REPO, metafs_env(DOGFOOD_HOME))
                for i in range(8)
            ]
            with ArmMonitor(db_path, lambda: list(active_pids)) as mon:
                wall_e_ms, res_e = _run_parallel_subprocs(cmds_e, mon, active_pids, pid_lock)
            apfs_a_exec = _apfs_space()
            leaked_leases = _check_remaining_leases(db_path)
            out["parallel_8x_exec"] = {
                "step": chosen_step,
                "solo_baseline_ms": round(solo_baseline_ms, 2),
                "wall_ms": round(wall_e_ms, 2),
                "speedup_vs_8x_solo_linear_x": round((solo_baseline_ms * 8.0) / wall_e_ms, 2) if wall_e_ms > 0 else None,
                "leaked_leases_after": leaked_leases,
                "agents": _agent_stats(res_e),
                "telemetry": mon.summary(),
                "apfs_delta": _apfs_delta(apfs_b_exec, apfs_a_exec),
            }
            print(
                "  dogfood repo 8x exec (%s): wall=%7.1fms  p50=%7.1fms  ok=%d/8  leases_peak=%d(jobs=%d)  leaked=%d  rss=%.1fMiB  io_peak=%.1fMB/s  apfs=%.2fMiB"
                % (
                    chosen_step, wall_e_ms, out["parallel_8x_exec"]["agents"]["p50_ms"],
                    out["parallel_8x_exec"]["agents"]["ok"],
                    out["parallel_8x_exec"]["telemetry"]["peak_active_leases"],
                    out["parallel_8x_exec"]["telemetry"]["peak_sum_jobs_granted"],
                    leaked_leases,
                    out["parallel_8x_exec"]["telemetry"]["peak_aggregate_rss_mib"] or 0,
                    out["parallel_8x_exec"]["telemetry"]["iostat_disk0_peak_mb_s"] or 0,
                    out["parallel_8x_exec"]["apfs_delta"]["statvfs_bavail_consumed_mib"],
                ),
                flush=True,
            )

            # 5. End-to-end lifecycle on ws-0
            lc: Dict[str, Any] = {}
            # 5a. fork --copy-build-cache
            apfs_bf = _apfs_space()
            tf0 = time.perf_counter()
            pf = run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["fork", "ws-0", "ws-0-child", "--copy-build-cache", "--json"], check=False)
            fork_ms = (time.perf_counter() - tf0) * 1000.0
            apfs_af = _apfs_space()
            fork_json = json.loads(pf.stdout) if pf.stdout.strip().startswith("{") else {}
            child_work = fork_json.get("data", {}).get("work_path") if fork_json.get("ok") else None
            if child_work:
                created_ws.append("ws-0-child")
            child_rebuild_ms = None
            child_rebuild_rc = None
            if child_work:
                tr0 = time.perf_counter()
                pr = run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["exec", "ws-0-child", "--jobs", "2", "--"] + DOGFOOD_BUILD_CMD.split(), check=False)
                child_rebuild_ms = round((time.perf_counter() - tr0) * 1000.0, 2)
                child_rebuild_rc = pr.returncode
            lc["fork_copy_build_cache"] = {
                "rc": pf.returncode,
                "elapsed_ms": round(fork_ms, 2),
                "apfs_delta": _apfs_delta(apfs_bf, apfs_af),
                "child_has_zig_cache": bool(child_work and os.path.isdir(os.path.join(child_work, ".zig-cache"))),
                "child_has_zig_out": bool(child_work and os.path.isdir(os.path.join(child_work, "zig-out"))),
                "child_rebuild_rc": child_rebuild_rc,
                "child_rebuild_ms": child_rebuild_ms,
                "json_data": fork_json.get("data"),
            }

            # 5b. diff
            pd = run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["diff", "ws-0", "--stat", "--json"], check=False)
            lc["diff"] = {"rc": pd.returncode, "json": json.loads(pd.stdout) if pd.stdout.strip().startswith("{") else pd.stdout}

            # 5c. checkpoint
            pck = run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["checkpoint", "ws-0", "-m", "dogfood ckpt", "--json"], check=False)
            pck_json = json.loads(pck.stdout) if pck.stdout.strip().startswith("{") else {}
            lc["checkpoint"] = {"rc": pck.returncode, "json": pck_json}
            ckpt_sel = "ckpt-%d" % pck_json.get("data", {}).get("seq", 1) if pck_json.get("ok") else "base"

            # 5d. modify + rebuild + rollback (verify inode preserved & content/build reverted)
            ws0_src = os.path.join(work_map["ws-0"], chosen_src_rel)
            pre_mod_content = open(ws0_src, "r").read()
            pre_mod_ino = os.stat(ws0_src).st_ino
            with open(ws0_src, "a") as f:
                f.write("// post-ckpt-mutation\n")
            run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["exec", "ws-0", "--jobs", "2", "--"] + DOGFOOD_BUILD_CMD.split(), check=False)
            prb = run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["rollback", "ws-0", "--to", ckpt_sel, "--json"], check=False)
            post_rb_content = open(ws0_src, "r").read()
            post_rb_ino = os.stat(ws0_src).st_ino
            prb_build = run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["exec", "ws-0", "--jobs", "2", "--"] + DOGFOOD_BUILD_CMD.split(), check=False)
            lc["rollback"] = {
                "target": ckpt_sel,
                "rc": prb.returncode,
                "inode_before": pre_mod_ino,
                "inode_after": post_rb_ino,
                "inode_preserved": pre_mod_ino == post_rb_ino,
                "content_reverted": post_rb_content == pre_mod_content,
                "post_rollback_rebuild_rc": prb_build.returncode,
                "json": json.loads(prb.stdout) if prb.stdout.strip().startswith("{") else prb.stdout,
            }

            # 5e. commit --dry-run (skip real branch export on dogfood repo for strict zero-mutation)
            pcm = run_metafs(
                bin_path, DOGFOOD_HOME, DOGFOOD_REPO,
                ["commit", "ws-0", "--dry-run", "--branch", "metafs/dogfood-probe", "-m", "probe", "--json"],
                check=False,
            )
            lc["commit_dry_run"] = {
                "rc": pcm.returncode,
                "note": "Real branch export skipped on dogfood repo to guarantee zero branch mutations; covered by E2E tests in src/cli/e2e_tests.zig.",
                "json": json.loads(pcm.stdout) if pcm.stdout.strip().startswith("{") else pcm.stderr,
            }

            # 5f. doctor
            pdoc = run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["doctor", "--json"], check=False)
            lc["doctor"] = {"rc": pdoc.returncode, "json": json.loads(pdoc.stdout) if pdoc.stdout.strip().startswith("{") else pdoc.stderr}
            out["lifecycle_ws0"] = lc

        # Cleanup all workspaces & hidden refs cleanly via MetaFS itself before removing DOGFOOD_HOME!
        for name in reversed(created_ws):
            run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["rm", name, "--force", "--json"], check=False)
        run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["gc", "--purge-tombstones", "--json"], check=False)
    finally:
        # Fallback: delete any lingering hidden refs/metafs/* if gc missed them, and record honestly!
        leftover_refs_before_fallback = m0.run_cmd(
            ["git", "-C", DOGFOOD_REPO, "for-each-ref", "--format=%(refname)", "refs/metafs"], check=False
        ).stdout.strip().splitlines()
        out["leftover_refs_after_metafs_gc"] = [r for r in leftover_refs_before_fallback if r]
        for ref in out["leftover_refs_after_metafs_gc"]:
            m0.run_cmd(["git", "-C", DOGFOOD_REPO, "update-ref", "-d", ref], check=False)
        m0.remove_tree(DOGFOOD_WS_ROOT)
        m0.remove_tree(DOGFOOD_HOME)

    post = _dogfood_snapshot()
    out["post_flight"] = post
    out["zero_pollution_ok"] = (
        post["head"] == pre["head"]
        and post["status_short"] == ""
        and post["refs_metafs"] == ""
        and post["top_level_entries"] == pre["top_level_entries"]
    )
    print(
        "  dogfood repo post-flight: zero_pollution=%s  leftover_refs_after_gc=%d"
        % (out["zero_pollution_ok"], len(out["leftover_refs_after_metafs_gc"])),
        flush=True,
    )
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description="MetaFS Wave 3C M2 Benchmark & Dogfooding Suite")
    parser.add_argument("--json-out", default=os.path.join(SCRIPT_DIR, "results_m2.json"))
    parser.add_argument("--exps", default="1,2a,2b,3", help="Comma-separated experiments to run")
    parser.add_argument("--merge", action="store_true", help="Merge into existing --json-out instead of overwriting")
    parser.add_argument("--keep-temp", action="store_true")
    args = parser.parse_args()

    exps = set(x.strip() for x in args.exps.split(",") if x.strip())
    os.makedirs(BENCH_BASE, exist_ok=True)
    rel_bin = ensure_release_bin()

    payload: Dict[str, Any] = {}
    if args.merge and os.path.exists(args.json_out):
        with open(args.json_out, "r") as f:
            payload = json.load(f)
        if "3" in exps and "exp3_dogfood" in payload:
            prev = payload["exp3_dogfood"]
            if prev.get("create_8x", {}).get("ok_count") == 0 and "exp3_attempt1_nested_git_rejected" not in payload:
                payload["exp3_attempt1_nested_git_rejected"] = prev
            elif prev.get("step_probed") is None and "exp3_attempt2_build_dir_excluded" not in payload:
                payload["exp3_attempt2_build_dir_excluded"] = prev
    else:
        payload = {
            "environment": m0.collect_env_info(REPO_ROOT, BENCH_BASE),
            "metafs_git_head": m0.run_cmd(["git", "-C", REPO_ROOT, "rev-parse", "HEAD"]).stdout.strip(),
            "binaries": {
                "debug": bin_info(DEBUG_BIN),
                "release_safe": bin_info(rel_bin),
            },
            "pre_suite_uptime": _read_uptime(),
        }
    print(
        "M2 Bench | HEAD=%s | RelSafe=%.2f MiB | %s | %d CPUs | %.1f GiB RAM | load=%s"
        % (
            payload["metafs_git_head"][:12],
            payload["binaries"]["release_safe"]["size_mib"],
            payload["environment"]["cpu"],
            payload["environment"]["logical_cpus"],
            payload["environment"]["ram_gib"],
            payload["pre_suite_uptime"]["loadavg_1m"],
        ),
        flush=True,
    )

    try:
        if "1" in exps:
            payload["exp1_cpp_parallel"] = exp1_cpp_parallel(rel_bin, BENCH_BASE)
        if "2a" in exps:
            payload["exp2a_rust_parallel"] = exp2a_rust_parallel(rel_bin, BENCH_BASE)
        if "2b" in exps:
            payload["exp2b_anti_stale"] = exp2b_anti_stale_regression(rel_bin, BENCH_BASE)
        if "3" in exps:
            payload["exp3_dogfood"] = exp3_dogfood(rel_bin, BENCH_BASE)

        os.makedirs(os.path.dirname(os.path.abspath(args.json_out)), exist_ok=True)
        with open(args.json_out, "w") as f:
            json.dump(payload, f, indent=2)
        print("Saved M2 JSON results to %s" % args.json_out, flush=True)
    finally:
        if not args.keep_temp:
            # Remove all benchmark work dirs under BENCH_BASE, keep clean exit
            m0.remove_tree(BENCH_BASE)
            m0.remove_tree(DOGFOOD_WS_ROOT)
            m0.remove_tree(DOGFOOD_HOME)
            print("Cleaned up temp dirs: %s, %s, %s" % (BENCH_BASE, DOGFOOD_WS_ROOT, DOGFOOD_HOME), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
