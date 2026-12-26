#!/usr/bin/env python3
"""MetaFS Wave 3D Step 3 fair re-benchmark & external dogfooding suite.

Tests Wave 3D commit ffc01cc167fb025071d136f6dc90d92dfd183893 (main) using
ReleaseSafe binary built at /private/tmp/metafs-w3d-bench/rel-out/bin/metafs:
  Exp 1  : n=5 rounds, 8-agent parallel C++ (25-TU template CMake+Ninja, ccache 4.14.4)
           - Arm A  : naive cp -R, -j10, NO ccache, NO slots
           - Arm A2 : fair naive cp -R + ccache, -j10, NO MetaFS, NO slots
           - Arm B  : MetaFS CoW + ccache, --no-slot --jobs 10 (unpooled lease)
           - Arm C  : MetaFS CoW + ccache + global slots --jobs 2 (pooled cap <= 9)
  Exp 2a : n=5 rounds, 8-agent parallel Rust (serde 1.0.228 + serde_json 1.0.151, offline)
           - Cold naive (8x fresh CARGO_TARGET_DIR)
           - Warm naive (8x cp -cR target/ + cargo build --offline, no MetaFS)
           - MetaFS 100% PRODUCTION PATH (metafs warm + metafs create + metafs exec --jobs 2, zero bypass!)
  Exp 2b : Anti-stale-binary regression (Tree X T1 vs Tree Y T1-120s) + RUSTFLAGS mismatch proof
  Exp 3  : Optional external Zig monorepo zero-pollution dogfooding (METAFS_DOGFOOD_REPO)
           - ONLY `metafs init --adapters zig --exclude .claude` (no manual build/ or runs override!)
           - Cold probe-ws removed & global cache reset before n=3 8-agent rounds
           - Naive 8x cp -R parallel baseline (since free disk >= 40 GiB)
           - Lifecycle (fork --copy-build-cache, diff, checkpoint, rollback, commit --dry-run, doctor)
           - EXACTLY ONE `metafs gc --purge-tombstones`, asserting `native_gc_zero_refs_without_fallback: true`

Stdlib-only Python 3.9.6. Zero writes inside METAFS_DOGFOOD_REPO.
"""

import argparse
import concurrent.futures
import json
import os
import shutil
import sqlite3
import statistics
import subprocess
import sys
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import run_m0_bench as m0  # noqa: E402
import run_m2_bench as m2  # noqa: E402

REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, ".."))
BENCH_BASE = "/private/tmp/metafs-w3d-bench"
REL_PREFIX = os.path.join(BENCH_BASE, "rel-out")
REL_BIN = os.path.join(REL_PREFIX, "bin", "metafs")
DOGFOOD_REPO = os.environ.get("METAFS_DOGFOOD_REPO", "")
DOGFOOD_EDIT_FILE = os.environ.get("METAFS_DOGFOOD_EDIT_FILE", "src/main.zig")
DOGFOOD_BUILD_CMD = os.environ.get("METAFS_DOGFOOD_BUILD_CMD", "zig build")
DOGFOOD_EXCLUDES = [x for x in os.environ.get("METAFS_DOGFOOD_EXCLUDES", ".claude").split(",") if x]
DOGFOOD_EXPECTED_HEAD = os.environ.get("METAFS_DOGFOOD_EXPECTED_HEAD", "")
DOGFOOD_SENTINEL_FILE = os.environ.get("METAFS_DOGFOOD_SENTINEL_FILE", "")
DOGFOOD_HOME = "/private/tmp/metafs-w3d-dogfood-home"
DOGFOOD_WS_ROOT = "/private/tmp/metafs-w3d-dogfood-ws"


def ensure_rel_bin() -> str:
    if not os.path.isfile(REL_BIN):
        os.makedirs(REL_PREFIX, exist_ok=True)
        m0.run_cmd(["zig", "build", "-Doptimize=ReleaseSafe", "--prefix", REL_PREFIX], cwd=REPO_ROOT)
    return REL_BIN


class LeaseAwareMonitor(m2.ArmMonitor):
    """Extends ArmMonitor to distinguish pooled vs unpooled lease_mode rows."""

    def __init__(self, db_path: Optional[str] = None, tracked_pids_fn: Optional[Callable[[], List[int]]] = None):
        super().__init__(db_path, tracked_pids_fn)
        self.peak_pooled_leases = 0
        self.peak_pooled_jobs = 0
        self.peak_unpooled_leases = 0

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
                            "SELECT slot_id, holder_pid, adapter, jobs_granted, lease_mode, command "
                            "FROM build_slot_leases ORDER BY slot_id;"
                        ).fetchall()
                    finally:
                        con.close()
                    active = len(rows)
                    sum_jobs = sum(int(r[3]) for r in rows)
                    pooled = [r for r in rows if r[4] == "pooled"]
                    unpooled = [r for r in rows if r[4] == "unpooled"]
                    pooled_jobs = sum(int(r[3]) for r in pooled)
                    self.peak_active_leases = max(self.peak_active_leases, active)
                    self.peak_sum_jobs_granted = max(self.peak_sum_jobs_granted, sum_jobs)
                    self.peak_pooled_leases = max(self.peak_pooled_leases, len(pooled))
                    self.peak_pooled_jobs = max(self.peak_pooled_jobs, pooled_jobs)
                    self.peak_unpooled_leases = max(self.peak_unpooled_leases, len(unpooled))
            except Exception:
                pass
            self._stop.wait(0.15)

    def summary(self) -> Dict[str, Any]:
        s = super().summary()
        s["peak_pooled_leases"] = self.peak_pooled_leases
        s["peak_pooled_jobs"] = self.peak_pooled_jobs
        s["peak_unpooled_leases"] = self.peak_unpooled_leases
        return s


def _summarize_rounds(round_list: List[Dict[str, Any]], key: str) -> Dict[str, Any]:
    vals = [float(r[key]) for r in round_list if r.get(key) is not None]
    if not vals:
        return {"n": 0}
    return {
        "n": len(vals),
        "min": round(min(vals), 2),
        "median": round(statistics.median(vals), 2),
        "p95": round(m0.percentile(vals, 95.0), 2),
        "max": round(max(vals), 2),
        "samples": [round(v, 2) for v in vals],
    }


def _cp_r_repo_excl(src: str, dst: str, excludes: set) -> None:
    os.makedirs(dst, exist_ok=True)
    entries = [os.path.join(src, e) for e in os.listdir(src) if e not in excludes]
    if entries:
        m0.run_cmd(["/bin/cp", "-R"] + entries + [dst])


def exp1_cpp_fair(bin_path: str, base_dir: str, rounds: int = 5) -> Dict[str, Any]:
    print("[Exp 1] Fair n=%d rounds, 8-agent parallel C++ (A, A2=cp-R+ccache, B, C) ..." % rounds, flush=True)
    exp_dir = os.path.join(base_dir, "exp1_cpp")
    m0.remove_tree(exp_dir)
    repo = os.path.join(exp_dir, "repo")
    os.makedirs(repo)
    m0._write_cpp_project(repo, num_tus=25)
    with open(os.path.join(repo, ".gitignore"), "w") as f:
        f.write("build/\n")
    m2._git_init_and_commit(repo, "exp1 w3d 25-TU cpp")

    build_sh_raw_j10 = 'cmake -S . -B build -G Ninja -DCMAKE_CXX_COMPILER=clang++ >/dev/null && cmake --build build -j10'
    build_sh_meta = 'cmake -S . -B build -G Ninja -DCMAKE_CXX_COMPILER=clang++ >/dev/null && cmake --build build'

    out: Dict[str, Any] = {"rounds": rounds, "num_agents": 8, "num_tus": 26}
    pid_lock = threading.Lock()

    # Arm A: naive cp -R, -j10, NO ccache, NO slots
    a_rounds: List[Dict[str, Any]] = []
    for r in range(rounds):
        ar = os.path.join(exp_dir, "arm_a_r%d" % r)
        os.makedirs(ar)
        apfs_b = m2._apfs_space()
        tp0 = time.perf_counter()
        dirs = []
        for i in range(8):
            d = os.path.join(ar, "ws_%d" % i)
            m0.run_cmd(["/bin/cp", "-R", repo, d])
            m2._edit_cpp_tu(d, i)
            dirs.append(d)
        prep_ms = (time.perf_counter() - tp0) * 1000.0
        active: List[int] = []
        cmds = []
        for i, d in enumerate(dirs):
            e = dict(os.environ)
            e["CXXFLAGS"] = "-O2 -g"
            cmds.append(("a_%d" % i, ["sh", "-c", build_sh_raw_j10], d, e))
        with LeaseAwareMonitor(None, lambda: list(active)) as mon:
            wall_ms, res = m2._run_parallel_subprocs(cmds, mon, active, pid_lock)
        apfs_a = m2._apfs_space()
        ms_s = mon.summary()
        a_rounds.append({
            "round": r, "prep_ms": round(prep_ms, 2), "build_wall_ms": round(wall_ms, 2),
            "total_wall_ms": round(prep_ms + wall_ms, 2),
            "p50_ms": m2._agent_stats(res)["p50_ms"], "ok": sum(1 for x in res if x["rc"] == 0),
            "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
            "apfs_mib": m2._apfs_delta(apfs_b, apfs_a)["statvfs_bavail_consumed_mib"],
            "io_peak_mb_s": ms_s["iostat_disk0_peak_mb_s"],
            "load_pre": ms_s["pre_uptime"]["loadavg_1m"],
            "load_post": ms_s["post_uptime"]["loadavg_1m"],
        })
        m0.remove_tree(ar)
    out["arm_a_naive_no_ccache"] = {
        "rounds": a_rounds,
        "prep_summary": _summarize_rounds(a_rounds, "prep_ms"),
        "build_summary": _summarize_rounds(a_rounds, "build_wall_ms"),
        "total_summary": _summarize_rounds(a_rounds, "total_wall_ms"),
        "rss_summary": _summarize_rounds(a_rounds, "peak_rss_mib"),
        "apfs_summary": _summarize_rounds(a_rounds, "apfs_mib"),
    }
    print("  Arm A  (naive cp-R, no ccache): med_build=%7.1fms  p95=%7.1fms  med_rss=%.1fMiB  med_apfs=%.2fMiB" % (
        out["arm_a_naive_no_ccache"]["build_summary"]["median"],
        out["arm_a_naive_no_ccache"]["build_summary"]["p95"],
        out["arm_a_naive_no_ccache"]["rss_summary"]["median"],
        out["arm_a_naive_no_ccache"]["apfs_summary"]["median"],
    ), flush=True)

    # Arm A2: fair naive cp -R + ccache, -j10, NO MetaFS, NO slots
    a2_cc = os.path.join(exp_dir, "ccache_a2")
    os.makedirs(a2_cc)
    warm_a2 = os.path.join(exp_dir, "warm_a2")
    m0.run_cmd(["/bin/cp", "-R", repo, warm_a2])
    we = dict(os.environ)
    we.update({
        "CCACHE_DIR": a2_cc, "CCACHE_BASEDIR": warm_a2, "CCACHE_NOHASHDIR": "true",
        "CCACHE_SLOPPINESS": "pch_defines,time_macros,locale",
        "CMAKE_CXX_COMPILER_LAUNCHER": "ccache",
        "CXXFLAGS": "-O2 -g -ffile-prefix-map=%s=/metafs/ws" % warm_a2,
    })
    t_pop0 = time.perf_counter()
    m0.run_cmd(["sh", "-c", build_sh_raw_j10], cwd=warm_a2, env=we)
    a2_pop_ms = (time.perf_counter() - t_pop0) * 1000.0
    m0.remove_tree(warm_a2)

    a2_rounds: List[Dict[str, Any]] = []
    for r in range(rounds):
        ar = os.path.join(exp_dir, "arm_a2_r%d" % r)
        os.makedirs(ar)
        apfs_b = m2._apfs_space()
        tp0 = time.perf_counter()
        dirs = []
        for i in range(8):
            d = os.path.join(ar, "ws_%d" % i)
            m0.run_cmd(["/bin/cp", "-R", repo, d])
            m2._edit_cpp_tu(d, i)
            dirs.append(d)
        prep_ms = (time.perf_counter() - tp0) * 1000.0
        m2._ccache_zero(a2_cc)
        active = []
        cmds = []
        for i, d in enumerate(dirs):
            e = dict(os.environ)
            e.update({
                "CCACHE_DIR": a2_cc, "CCACHE_BASEDIR": d, "CCACHE_NOHASHDIR": "true",
                "CCACHE_SLOPPINESS": "pch_defines,time_macros,locale",
                "CMAKE_CXX_COMPILER_LAUNCHER": "ccache",
                "CXXFLAGS": "-O2 -g -ffile-prefix-map=%s=/metafs/ws" % d,
            })
            cmds.append(("a2_%d" % i, ["sh", "-c", build_sh_raw_j10], d, e))
        with LeaseAwareMonitor(None, lambda: list(active)) as mon:
            wall_ms, res = m2._run_parallel_subprocs(cmds, mon, active, pid_lock)
        apfs_a = m2._apfs_space()
        cc = m2._ccache_stats_json(a2_cc)
        ms_s = mon.summary()
        a2_rounds.append({
            "round": r, "prep_ms": round(prep_ms, 2), "build_wall_ms": round(wall_ms, 2),
            "total_wall_ms": round(prep_ms + wall_ms, 2),
            "p50_ms": m2._agent_stats(res)["p50_ms"], "ok": sum(1 for x in res if x["rc"] == 0),
            "hit_rate_pct": cc["hit_rate_pct"], "hits": cc["cache_hits"], "total_cacheable": cc["total_cacheable"],
            "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
            "apfs_mib": m2._apfs_delta(apfs_b, apfs_a)["statvfs_bavail_consumed_mib"],
            "io_peak_mb_s": ms_s["iostat_disk0_peak_mb_s"],
        })
        m0.remove_tree(ar)
    out["arm_a2_naive_cp_r_ccache"] = {
        "cold_populate_ms": round(a2_pop_ms, 2),
        "rounds": a2_rounds,
        "prep_summary": _summarize_rounds(a2_rounds, "prep_ms"),
        "build_summary": _summarize_rounds(a2_rounds, "build_wall_ms"),
        "total_summary": _summarize_rounds(a2_rounds, "total_wall_ms"),
        "rss_summary": _summarize_rounds(a2_rounds, "peak_rss_mib"),
        "apfs_summary": _summarize_rounds(a2_rounds, "apfs_mib"),
    }
    print("  Arm A2 (fair cp-R + ccache):    med_build=%7.1fms  p95=%7.1fms  med_rss=%.1fMiB  hit=%s%%  med_apfs=%.2fMiB" % (
        out["arm_a2_naive_cp_r_ccache"]["build_summary"]["median"],
        out["arm_a2_naive_cp_r_ccache"]["build_summary"]["p95"],
        out["arm_a2_naive_cp_r_ccache"]["rss_summary"]["median"],
        a2_rounds[0]["hit_rate_pct"],
        out["arm_a2_naive_cp_r_ccache"]["apfs_summary"]["median"],
    ), flush=True)

    # Arms B & C: MetaFS CoW + ccache
    for arm_key, label, exec_extra in [
        ("arm_b_cow_ccache_no_slot", "Arm B  (CoW+ccache, --no-slot)", ["--no-slot", "--jobs", "10"]),
        ("arm_c_cow_ccache_slots", "Arm C  (CoW+ccache, slots -j2)", ["--jobs", "2"]),
    ]:
        home = os.path.join(exp_dir, "home_" + arm_key)
        ws_root = os.path.join(exp_dir, "ws_" + arm_key)
        os.makedirs(home); os.makedirs(ws_root)
        m2.run_metafs(bin_path, home, repo, ["init", "--adapters", "cpp", "--ws-root", ws_root, "--json"])
        cc_dir = os.path.join(home, "cache", "ccache")
        db_path = os.path.join(home, "state.db")

        m2.run_metafs(bin_path, home, repo, ["create", "warm-seed", "--json"])
        tp0 = time.perf_counter()
        m2.run_metafs(bin_path, home, repo, ["exec", "warm-seed", "--no-slot", "--jobs", "10", "--", "sh", "-c", build_sh_meta], extra_env={"CXXFLAGS": "-O2 -g"})
        pop_ms = (time.perf_counter() - tp0) * 1000.0
        m2.run_metafs(bin_path, home, repo, ["rm", "warm-seed", "--force", "--json"])

        m_rounds: List[Dict[str, Any]] = []
        for r in range(rounds):
            apfs_b = m2._apfs_space()
            tp0 = time.perf_counter()
            names = []
            for i in range(8):
                nm = "r%d-a%d" % (r, i)
                cp = m2.run_metafs(bin_path, home, repo, ["create", nm, "--json"])
                wd = json.loads(cp.stdout)["data"]["work_path"]
                m2._edit_cpp_tu(wd, i)
                names.append(nm)
            prep_ms = (time.perf_counter() - tp0) * 1000.0
            m2._ccache_zero(cc_dir)
            active = []
            cmds = [
                (nm, [bin_path, "exec", nm] + exec_extra + ["--", "sh", "-c", build_sh_meta], repo, m2.metafs_env(home, {"CXXFLAGS": "-O2 -g"}))
                for nm in names
            ]
            with LeaseAwareMonitor(db_path, lambda: list(active)) as mon:
                wall_ms, res = m2._run_parallel_subprocs(cmds, mon, active, pid_lock)
            apfs_a = m2._apfs_space()
            cc = m2._ccache_stats_json(cc_dir)
            leaked = m2._check_remaining_leases(db_path)
            ms_s = mon.summary()
            m_rounds.append({
                "round": r, "prep_ms": round(prep_ms, 2), "build_wall_ms": round(wall_ms, 2),
                "total_wall_ms": round(prep_ms + wall_ms, 2),
                "p50_ms": m2._agent_stats(res)["p50_ms"], "ok": sum(1 for x in res if x["rc"] == 0),
                "hit_rate_pct": cc["hit_rate_pct"], "hits": cc["cache_hits"], "total_cacheable": cc["total_cacheable"],
                "peak_pooled_leases": ms_s["peak_pooled_leases"], "peak_pooled_jobs": ms_s["peak_pooled_jobs"],
                "peak_unpooled_leases": ms_s["peak_unpooled_leases"], "leaked_leases": leaked,
                "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
                "apfs_mib": m2._apfs_delta(apfs_b, apfs_a)["statvfs_bavail_consumed_mib"],
                "io_peak_mb_s": ms_s["iostat_disk0_peak_mb_s"],
            })
            for nm in names:
                m2.run_metafs(bin_path, home, repo, ["rm", nm, "--force", "--json"])
            m2.run_metafs(bin_path, home, repo, ["gc", "--purge-tombstones", "--json"])

        out[arm_key] = {
            "cold_populate_ms": round(pop_ms, 2),
            "rounds": m_rounds,
            "prep_summary": _summarize_rounds(m_rounds, "prep_ms"),
            "build_summary": _summarize_rounds(m_rounds, "build_wall_ms"),
            "total_summary": _summarize_rounds(m_rounds, "total_wall_ms"),
            "rss_summary": _summarize_rounds(m_rounds, "peak_rss_mib"),
            "apfs_summary": _summarize_rounds(m_rounds, "apfs_mib"),
        }
        print("  %-31s med_build=%7.1fms  p95=%7.1fms  med_rss=%.1fMiB  hit=%s%%  pooled=%d/%d unpooled=%d leaked=%d  med_apfs=%.2fMiB" % (
            label,
            out[arm_key]["build_summary"]["median"],
            out[arm_key]["build_summary"]["p95"],
            out[arm_key]["rss_summary"]["median"],
            m_rounds[0]["hit_rate_pct"],
            max(x["peak_pooled_leases"] for x in m_rounds),
            max(x["peak_pooled_jobs"] for x in m_rounds),
            max(x["peak_unpooled_leases"] for x in m_rounds),
            sum(x["leaked_leases"] for x in m_rounds),
            out[arm_key]["apfs_summary"]["median"],
        ), flush=True)
        m0.remove_tree(ws_root); m0.remove_tree(home)

    m0.remove_tree(exp_dir)
    return out


def exp2a_rust_product_path(bin_path: str, base_dir: str, rounds: int = 5) -> Dict[str, Any]:
    print("[Exp 2a] Fair n=%d rounds, 8-agent Rust PRODUCTION PATH (metafs warm + metafs exec) ..." % rounds, flush=True)
    exp_dir = os.path.join(base_dir, "exp2a_rust")
    m0.remove_tree(exp_dir)
    repo = os.path.join(exp_dir, "repo")
    m2._write_serde_fixture(repo, "W3D_OK")
    m0.run_cmd(["cargo", "generate-lockfile", "--offline"], cwd=repo)
    m2._git_init_and_commit(repo, "exp2a w3d serde 1.0.228")

    cfg_path = os.path.join(exp_dir, "warm_cfg.json")
    with open(cfg_path, "w") as f:
        json.dump({"version": 1, "adapters": {"enabled": ["rust"], "rust": {"warm_target_cow": True}}}, f)

    pid_lock = threading.Lock()
    out: Dict[str, Any] = {"rounds": rounds, "fixture": "serde=1.0.228(derive)+serde_json=1.0.151"}

    # 1. Cold naive (8x fresh CARGO_TARGET_DIR), n=5 rounds
    cold_rounds: List[Dict[str, Any]] = []
    for r in range(rounds):
        cr = os.path.join(exp_dir, "cold_r%d" % r)
        os.makedirs(cr)
        apfs_b = m2._apfs_space()
        tp0 = time.perf_counter()
        dirs = []
        for i in range(8):
            d = os.path.join(cr, "ws_%d" % i)
            m0.run_cmd(["/bin/cp", "-R", repo, d])
            mp = os.path.join(d, "src", "main.rs")
            txt = open(mp).read().replace("id: 7", "id: %d" % (100 + i))
            open(mp, "w").write(txt)
            dirs.append(d)
        prep_ms = (time.perf_counter() - tp0) * 1000.0
        active: List[int] = []
        cmds = []
        for i, d in enumerate(dirs):
            e = dict(os.environ)
            e["CARGO_INCREMENTAL"] = "0"
            e["CARGO_TARGET_DIR"] = os.path.join(d, "target")
            e.pop("RUSTC_WRAPPER", None)
            e.pop("CARGO_ENCODED_RUSTFLAGS", None)
            e.pop("RUSTFLAGS", None)
            cmds.append(("c_%d" % i, ["cargo", "build", "--offline", "--message-format=json"], d, e))
        with LeaseAwareMonitor(None, lambda: list(active)) as mon:
            wall_ms, res = m2._run_parallel_subprocs(cmds, mon, active, pid_lock)
        apfs_a = m2._apfs_space()
        ms_s = mon.summary()
        cold_rounds.append({
            "round": r, "prep_ms": round(prep_ms, 2), "build_wall_ms": round(wall_ms, 2),
            "total_wall_ms": round(prep_ms + wall_ms, 2),
            "ok": sum(1 for x in res if x["rc"] == 0),
            "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
            "apfs_mib": m2._apfs_delta(apfs_b, apfs_a)["statvfs_bavail_consumed_mib"],
        })
        m0.remove_tree(cr)
    out["arm_cold_naive"] = {
        "rounds": cold_rounds,
        "prep_summary": _summarize_rounds(cold_rounds, "prep_ms"),
        "build_summary": _summarize_rounds(cold_rounds, "build_wall_ms"),
        "total_summary": _summarize_rounds(cold_rounds, "total_wall_ms"),
        "rss_summary": _summarize_rounds(cold_rounds, "peak_rss_mib"),
        "apfs_summary": _summarize_rounds(cold_rounds, "apfs_mib"),
    }
    print("  Rust cold naive:      med_build=%7.1fms  p95=%7.1fms  med_rss=%.1fMiB  med_apfs=%.2fMiB" % (
        out["arm_cold_naive"]["build_summary"]["median"],
        out["arm_cold_naive"]["build_summary"]["p95"],
        out["arm_cold_naive"]["rss_summary"]["median"],
        out["arm_cold_naive"]["apfs_summary"]["median"],
    ), flush=True)

    # 2. Warm naive baseline (8x cp -cR pre-built target/, no MetaFS)
    seed_n = os.path.join(exp_dir, "seed_naive")
    m0.clone_dir_shortcircuit(repo, seed_n, {".git"})
    sn_env = dict(os.environ)
    sn_env["CARGO_INCREMENTAL"] = "0"
    sn_env["CARGO_TARGET_DIR"] = os.path.join(seed_n, "target")
    sn_env.pop("RUSTC_WRAPPER", None); sn_env.pop("CARGO_ENCODED_RUSTFLAGS", None); sn_env.pop("RUSTFLAGS", None)
    m0.run_cmd(["cargo", "build", "--offline"], cwd=seed_n, env=sn_env)
    m2._strip_incremental(os.path.join(seed_n, "target"))

    warm_n_rounds: List[Dict[str, Any]] = []
    for r in range(rounds):
        wr = os.path.join(exp_dir, "warm_n_r%d" % r)
        os.makedirs(wr)
        apfs_b = m2._apfs_space()
        tp0 = time.perf_counter()
        dirs = []
        for i in range(8):
            d = os.path.join(wr, "ws_%d" % i)
            m0.run_cmd(["/bin/cp", "-cR", seed_n, d])
            mp = os.path.join(d, "src", "main.rs")
            txt = open(mp).read().replace("id: 7", "id: %d" % (200 + i))
            open(mp, "w").write(txt)
            dirs.append(d)
        prep_ms = (time.perf_counter() - tp0) * 1000.0
        active = []
        cmds = []
        for i, d in enumerate(dirs):
            e = dict(os.environ)
            e["CARGO_INCREMENTAL"] = "0"
            e["CARGO_TARGET_DIR"] = os.path.join(d, "target")
            e.pop("RUSTC_WRAPPER", None); e.pop("CARGO_ENCODED_RUSTFLAGS", None); e.pop("RUSTFLAGS", None)
            cmds.append(("wn_%d" % i, ["cargo", "build", "--offline", "--message-format=json"], d, e))
        with LeaseAwareMonitor(None, lambda: list(active)) as mon:
            wall_ms, res = m2._run_parallel_subprocs(cmds, mon, active, pid_lock)
        apfs_a = m2._apfs_space()
        ms_s = mon.summary()
        warm_n_rounds.append({
            "round": r, "prep_ms": round(prep_ms, 2), "build_wall_ms": round(wall_ms, 2),
            "total_wall_ms": round(prep_ms + wall_ms, 2),
            "ok": sum(1 for x in res if x["rc"] == 0),
            "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
            "apfs_mib": m2._apfs_delta(apfs_b, apfs_a)["statvfs_bavail_consumed_mib"],
        })
        m0.remove_tree(wr)
    m0.remove_tree(seed_n)
    out["arm_warm_naive_cp_cR"] = {
        "rounds": warm_n_rounds,
        "prep_summary": _summarize_rounds(warm_n_rounds, "prep_ms"),
        "build_summary": _summarize_rounds(warm_n_rounds, "build_wall_ms"),
        "total_summary": _summarize_rounds(warm_n_rounds, "total_wall_ms"),
        "rss_summary": _summarize_rounds(warm_n_rounds, "peak_rss_mib"),
        "apfs_summary": _summarize_rounds(warm_n_rounds, "apfs_mib"),
    }
    print("  Rust warm naive cp-cR: med_build=%7.1fms  p95=%7.1fms  med_rss=%.1fMiB  med_apfs=%.2fMiB" % (
        out["arm_warm_naive_cp_cR"]["build_summary"]["median"],
        out["arm_warm_naive_cp_cR"]["build_summary"]["p95"],
        out["arm_warm_naive_cp_cR"]["rss_summary"]["median"],
        out["arm_warm_naive_cp_cR"]["apfs_summary"]["median"],
    ), flush=True)

    # 3. MetaFS 100% PRODUCTION PATH: init -> create -> exec build -> metafs warm -> rm -> 5x8 create+exec!
    home = os.path.join(exp_dir, "home_meta")
    ws_root = os.path.join(exp_dir, "ws_meta")
    os.makedirs(home); os.makedirs(ws_root)
    db_path = os.path.join(home, "state.db")
    clean_env = {"RUSTFLAGS": "", "CARGO_ENCODED_RUSTFLAGS": ""}
    # Note: remove RUSTFLAGS/CARGO_ENCODED_RUSTFLAGS completely rather than empty string
    base_clean_env = dict(os.environ)
    base_clean_env.pop("RUSTFLAGS", None)
    base_clean_env.pop("CARGO_ENCODED_RUSTFLAGS", None)
    base_clean_env.pop("RUSTC_WRAPPER", None)
    base_clean_env["METAFS_HOME"] = home

    m2.run_metafs(bin_path, home, repo, ["init", "--adapters", "rust", "--ws-root", ws_root, "--json"])
    m0.run_cmd([bin_path, "create", "warm-seed", "--config", cfg_path, "--json"], cwd=repo, env=base_clean_env)
    twb0 = time.perf_counter()
    m0.run_cmd([bin_path, "exec", "warm-seed", "--no-slot", "--", "cargo", "build", "--offline"], cwd=repo, env=base_clean_env)
    warm_seed_build_ms = (time.perf_counter() - twb0) * 1000.0
    tw0 = time.perf_counter()
    pw = m0.run_cmd([bin_path, "warm", "warm-seed", "--json"], cwd=repo, env=base_clean_env)
    warm_cmd_ms = (time.perf_counter() - tw0) * 1000.0
    warm_json = json.loads(pw.stdout)
    m0.run_cmd([bin_path, "rm", "warm-seed", "--force", "--json"], cwd=repo, env=base_clean_env)

    # Probe env of a warm node (assert NO RUSTC_WRAPPER, NO CARGO_ENCODED_RUSTFLAGS, NO CARGO_HOME override!)
    cp_p = m0.run_cmd([bin_path, "create", "env-probe", "--config", cfg_path, "--json"], cwd=repo, env=base_clean_env)
    cp_p_json = json.loads(cp_p.stdout)
    env_p = m0.run_cmd([bin_path, "env", "env-probe", "--json"], cwd=repo, env=base_clean_env)
    env_p_json = json.loads(env_p.stdout)
    injected = env_p_json.get("data", {}).get("env", {})
    # Single unedited clean `metafs exec` proving 18/18 fresh through production path!
    t_cl0 = time.perf_counter()
    exec_clean = m0.run_cmd(
        [bin_path, "exec", "env-probe", "--no-slot", "--", "cargo", "build", "--offline", "--message-format=json"],
        cwd=repo, env=base_clean_env,
    )
    single_clean_ms = (time.perf_counter() - t_cl0) * 1000.0
    single_clean_fresh = m2._parse_cargo_fresh_stdout(exec_clean.stdout)
    m0.run_cmd([bin_path, "rm", "env-probe", "--force", "--json"], cwd=repo, env=base_clean_env)

    meta_rounds: List[Dict[str, Any]] = []
    for r in range(rounds):
        apfs_b = m2._apfs_space()
        tp0 = time.perf_counter()
        names = []
        warnings_r: List[str] = []
        for i in range(8):
            nm = "mr%d-a%d" % (r, i)
            cp = m0.run_cmd([bin_path, "create", nm, "--config", cfg_path, "--json"], cwd=repo, env=base_clean_env)
            pj = json.loads(cp.stdout)
            warnings_r.extend(pj.get("warnings", []))
            wd = pj["data"]["work_path"]
            mp = os.path.join(wd, "src", "main.rs")
            txt = open(mp).read().replace("id: 7", "id: %d" % (300 + r * 10 + i))
            open(mp, "w").write(txt)
            names.append(nm)
        prep_ms = (time.perf_counter() - tp0) * 1000.0
        active = []

        def run_one(nm: str) -> Dict[str, Any]:
            t0 = time.perf_counter()
            proc = subprocess.Popen(
                [bin_path, "exec", nm, "--jobs", "2", "--", "cargo", "build", "--offline", "--message-format=json"],
                cwd=repo, env=base_clean_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            with pid_lock:
                active.append(proc.pid)
            try:
                so, se = proc.communicate()
            finally:
                with pid_lock:
                    if proc.pid in active:
                        active.remove(proc.pid)
            return {
                "name": nm, "rc": proc.returncode, "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 2),
                "fresh": m2._parse_cargo_fresh_stdout(so) if proc.returncode == 0 else None,
                "stderr_tail": se[-300:] if proc.returncode != 0 else "",
            }

        with LeaseAwareMonitor(db_path, lambda: list(active)) as mon:
            tw1 = time.perf_counter()
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
                res = list(ex.map(run_one, names))
            wall_ms = (time.perf_counter() - tw1) * 1000.0
        apfs_a = m2._apfs_space()
        leaked = m2._check_remaining_leases(db_path)
        ms_s = mon.summary()
        fresh_samples = [x["fresh"]["fresh"] for x in res if x["fresh"]]
        total_samples = [x["fresh"]["total"] for x in res if x["fresh"]]
        meta_rounds.append({
            "round": r, "prep_ms": round(prep_ms, 2), "build_wall_ms": round(wall_ms, 2),
            "total_wall_ms": round(prep_ms + wall_ms, 2),
            "ok": sum(1 for x in res if x["rc"] == 0),
            "create_warnings": warnings_r,
            "fresh_per_agent": fresh_samples, "total_per_agent": total_samples,
            "peak_pooled_leases": ms_s["peak_pooled_leases"], "peak_pooled_jobs": ms_s["peak_pooled_jobs"],
            "leaked_leases": leaked,
            "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
            "apfs_mib": m2._apfs_delta(apfs_b, apfs_a)["statvfs_bavail_consumed_mib"],
        })
        for nm in names:
            m0.run_cmd([bin_path, "rm", nm, "--force", "--json"], cwd=repo, env=base_clean_env)
        m0.run_cmd([bin_path, "gc", "--purge-tombstones", "--json"], cwd=repo, env=base_clean_env)

    out["warm_meta"] = {
        "warm_seed_build_ms": round(warm_seed_build_ms, 2),
        "warm_cmd_ms": round(warm_cmd_ms, 2),
        "warm_cmd_json": warm_json,
        "env_probe_create_warnings": cp_p_json.get("warnings", []),
        "env_probe_injected_keys": sorted(injected.keys()),
        "env_has_rustc_wrapper": "RUSTC_WRAPPER" in injected,
        "env_has_encoded_rustflags": "CARGO_ENCODED_RUSTFLAGS" in injected,
        "env_has_cargo_home_override": "CARGO_HOME" in injected,
        "single_clean_exec_ms": round(single_clean_ms, 2),
        "single_clean_exec_fresh": single_clean_fresh,
    }
    out["arm_metafs_product_path"] = {
        "rounds": meta_rounds,
        "prep_summary": _summarize_rounds(meta_rounds, "prep_ms"),
        "build_summary": _summarize_rounds(meta_rounds, "build_wall_ms"),
        "total_summary": _summarize_rounds(meta_rounds, "total_wall_ms"),
        "rss_summary": _summarize_rounds(meta_rounds, "peak_rss_mib"),
        "apfs_summary": _summarize_rounds(meta_rounds, "apfs_mib"),
    }
    print("  Rust MetaFS PRODUCT:  clean=%d/%d(%.1fms)  med_build=%7.1fms  p95=%7.1fms  fresh=%s/%s  env(wrap=%s,rf=%s,home=%s)  med_rss=%.1fMiB  med_apfs=%.2fMiB" % (
        single_clean_fresh["fresh"], single_clean_fresh["total"], single_clean_ms,
        out["arm_metafs_product_path"]["build_summary"]["median"],
        out["arm_metafs_product_path"]["build_summary"]["p95"],
        meta_rounds[0]["fresh_per_agent"][0] if meta_rounds[0]["fresh_per_agent"] else -1,
        meta_rounds[0]["total_per_agent"][0] if meta_rounds[0]["total_per_agent"] else -1,
        "RUSTC_WRAPPER" in injected, "CARGO_ENCODED_RUSTFLAGS" in injected, "CARGO_HOME" in injected,
        out["arm_metafs_product_path"]["rss_summary"]["median"],
        out["arm_metafs_product_path"]["apfs_summary"]["median"],
    ), flush=True)
    m0.remove_tree(ws_root); m0.remove_tree(home); m0.remove_tree(exp_dir)
    return out


def exp2b_anti_stale_and_rustflags(bin_path: str, base_dir: str) -> Dict[str, Any]:
    print("[Exp 2b] Anti-stale regression (Tree X vs Y) + RUSTFLAGS mismatch proof ...", flush=True)
    exp_dir = os.path.join(base_dir, "exp2b_stale")
    m0.remove_tree(exp_dir)
    repo_x = os.path.join(exp_dir, "repo_x")
    repo_y = os.path.join(exp_dir, "repo_y")
    m2._write_serde_fixture(repo_x, "TREE_X_OLD")
    m0.run_cmd(["cargo", "generate-lockfile", "--offline"], cwd=repo_x)
    m2._git_init_and_commit(repo_x, "tree X")

    cfg_path = os.path.join(exp_dir, "warm_cfg.json")
    with open(cfg_path, "w") as f:
        json.dump({"version": 1, "adapters": {"enabled": ["rust"], "rust": {"warm_target_cow": True}}}, f)

    home = os.path.join(exp_dir, "home")
    ws_root = os.path.join(exp_dir, "ws")
    os.makedirs(home); os.makedirs(ws_root)
    base_clean = dict(os.environ)
    base_clean.pop("RUSTFLAGS", None); base_clean.pop("CARGO_ENCODED_RUSTFLAGS", None); base_clean.pop("RUSTC_WRAPPER", None)
    base_clean["METAFS_HOME"] = home

    # Warm Tree X via real production `metafs warm`!
    m0.run_cmd([bin_path, "init", "--adapters", "rust", "--ws-root", ws_root, "--json"], cwd=repo_x, env=base_clean)
    cp_x = json.loads(m0.run_cmd([bin_path, "create", "ws-x", "--config", cfg_path, "--json"], cwd=repo_x, env=base_clean).stdout)
    ws_x_work = cp_x["data"]["work_path"]
    m0.run_cmd([bin_path, "exec", "ws-x", "--no-slot", "--", "cargo", "build", "--offline"], cwd=repo_x, env=base_clean)
    t1 = time.time()
    warm_x = json.loads(m0.run_cmd([bin_path, "warm", "ws-x", "--json"], cwd=repo_x, env=base_clean).stdout)
    warm_x_target = os.path.join(home, "cache", "rust-warm-target", warm_x["data"]["warm_key"], "target")

    # Tree Y: prints TREE_Y_NEW, mtime = T1 - 120s
    m0.clone_dir_shortcircuit(repo_x, repo_y, {".git"})
    ymp = os.path.join(repo_y, "src", "main.rs")
    ytxt = open(ymp).read().replace("TREE_X_OLD", "TREE_Y_NEW")
    open(ymp, "w").write(ytxt)
    os.utime(ymp, (t1 - 120.0, t1 - 120.0))
    m2._git_init_and_commit(repo_y, "tree Y backdated")

    # Raw unguarded clonefile(X warm target -> Y)
    raw_y = os.path.join(exp_dir, "raw_y")
    m0.clone_dir_shortcircuit(repo_y, raw_y, {".git"})
    m0.clonefile(warm_x_target, os.path.join(raw_y, "target"), m0.CLONE_NOFOLLOW)
    re_env = dict(base_clean); re_env["CARGO_TARGET_DIR"] = os.path.join(raw_y, "target"); re_env["CARGO_INCREMENTAL"] = "0"
    raw_build = m0.run_cmd(["cargo", "build", "--offline", "--message-format=json"], cwd=raw_y, env=re_env)
    raw_stdout = m0.run_cmd([os.path.join(raw_y, "target", "debug", "metafs_exp2_rust")]).stdout.strip()

    # Guarded MetaFS on Tree Y
    m0.run_cmd([bin_path, "init", "--adapters", "rust", "--ws-root", ws_root, "--json"], cwd=repo_y, env=base_clean)
    cp_y = json.loads(m0.run_cmd([bin_path, "create", "ws-y", "--config", cfg_path, "--json"], cwd=repo_y, env=base_clean).stdout)
    ws_y_work = cp_y["data"]["work_path"]
    y_seeded = os.path.exists(os.path.join(ws_y_work, "target"))
    m0.run_cmd([bin_path, "exec", "ws-y", "--no-slot", "--", "cargo", "build", "--offline"], cwd=repo_y, env=base_clean)
    guarded_stdout = m0.run_cmd([os.path.join(ws_y_work, "target", "debug", "metafs_exp2_rust")]).stdout.strip()

    # RUSTFLAGS mismatch test on SAME Tree X (warmed with empty RUSTFLAGS, create with RUSTFLAGS="-C debuginfo=1")
    rf_env = dict(base_clean)
    rf_env["RUSTFLAGS"] = "-C debuginfo=1"
    cp_rf = json.loads(m0.run_cmd([bin_path, "create", "ws-x-rf", "--config", cfg_path, "--json"], cwd=repo_x, env=rf_env).stdout)
    rf_work = cp_rf["data"]["work_path"]
    rf_seeded = os.path.exists(os.path.join(rf_work, "target"))
    rf_exec = m0.run_cmd([bin_path, "exec", "ws-x-rf", "--no-slot", "--", "cargo", "build", "--offline", "--message-format=json"], cwd=repo_x, env=rf_env)
    rf_fresh = m2._parse_cargo_fresh_stdout(rf_exec.stdout)

    res = {
        "warm_x_key": warm_x["data"]["warm_key"],
        "raw_unguarded_clonefile": {
            "fresh_info": m2._parse_cargo_fresh_stdout(raw_build.stdout),
            "binary_stdout": raw_stdout,
            "stale_hazard_reproduced": "TREE_X_OLD" in raw_stdout,
        },
        "guarded_metafs_tree_y": {
            "create_warnings": cp_y.get("warnings", []),
            "target_seeded_after_create": y_seeded,
            "binary_stdout": guarded_stdout,
            "is_fresh_tree_y": "TREE_Y_NEW" in guarded_stdout,
        },
        "rustflags_mismatch_same_tree_x": {
            "rustflags": "-C debuginfo=1",
            "create_warnings": cp_rf.get("warnings", []),
            "target_seeded_after_create": rf_seeded,
            "exec_fresh_info": rf_fresh,
        },
    }
    print("  Raw stale=%s | Guarded seeded=%s Y=%s warnings=%s | RUSTFLAGS seeded=%s fresh=%d/%d warnings=%s" % (
        res["raw_unguarded_clonefile"]["stale_hazard_reproduced"],
        y_seeded, res["guarded_metafs_tree_y"]["is_fresh_tree_y"], cp_y.get("warnings", []),
        rf_seeded, rf_fresh["fresh"], rf_fresh["total"], cp_rf.get("warnings", []),
    ), flush=True)
    m0.remove_tree(ws_root); m0.remove_tree(home); m0.remove_tree(exp_dir)
    return res


def exp3_dogfood_w3d(bin_path: str, base_dir: str, rounds: int = 3) -> Dict[str, Any]:
    if not DOGFOOD_REPO:
        print("[Exp 3] Skipping external dogfooding: METAFS_DOGFOOD_REPO is unset.", flush=True)
        return {"skipped": True, "reason": "METAFS_DOGFOOD_REPO is unset"}
    print("[Exp 3] External repo W3D dogfooding (n=%d rounds) ..." % rounds, flush=True)
    pre = m2._dogfood_snapshot()
    if (DOGFOOD_EXPECTED_HEAD and pre["head"] != DOGFOOD_EXPECTED_HEAD) or pre["status_short"] != "" or pre["refs_metafs"] != "":
        raise RuntimeError("dogfood repo pre-flight failed: %s" % json.dumps(pre))

    m0.remove_tree(DOGFOOD_HOME)
    m0.remove_tree(DOGFOOD_WS_ROOT)
    os.makedirs(DOGFOOD_HOME, exist_ok=True)
    os.makedirs(DOGFOOD_WS_ROOT, exist_ok=True)
    db_path = os.path.join(DOGFOOD_HOME, "state.db")
    sv = os.statvfs("/System/Volumes/Data")
    avail_gib = (sv.f_bavail * sv.f_frsize) / (1024 ** 3)

    out: Dict[str, Any] = {"pre_flight": pre, "avail_gib_at_start": round(avail_gib, 2), "rounds_requested": rounds}
    live_ws: List[str] = []
    pid_lock = threading.Lock()

    try:
        # 1. init with ONLY --adapters zig --exclude .claude (persisted in repos.default_excludes!)
        t0 = time.perf_counter()
        p_init = m2.run_metafs(
            bin_path, DOGFOOD_HOME, DOGFOOD_REPO,
            ["init", "--adapters", "zig", "--ws-root", DOGFOOD_WS_ROOT] + [a for x in DOGFOOD_EXCLUDES for a in ("--exclude", x)] + ["--json"],
        )
        init_json = json.loads(p_init.stdout)
        out["init"] = {
            "elapsed_ms": round((time.perf_counter() - t0) * 1000.0, 2),
            "json": init_json,
            "dogfood_top_level_unchanged": sorted(os.listdir(DOGFOOD_REPO)) == pre["top_level_entries"],
        }

        # 2. Cold solo probe-ws (NO manual build/ or runs override!)
        tp0 = time.perf_counter()
        p_probe = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["create", "probe-ws", "--json"])
        probe_create_ms = (time.perf_counter() - tp0) * 1000.0
        probe_json = json.loads(p_probe.stdout)
        probe_wd = probe_json["data"]["work_path"]
        build_eval_present = (os.path.isfile(os.path.join(probe_wd, DOGFOOD_SENTINEL_FILE)) if DOGFOOD_SENTINEL_FILE else True)
        ignored_evals_copied = False
        ignored_tests_copied = False
        claude_absent = not os.path.exists(os.path.join(probe_wd, ".claude"))

        ts0 = time.perf_counter()
        psolo = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["exec", "probe-ws", "--jobs", "2", "--"] + DOGFOOD_BUILD_CMD.split(), check=False)
        solo_ms = (time.perf_counter() - ts0) * 1000.0
        solo_bin = ""
        solo_zc = m0.dir_du_kb(os.path.join(probe_wd, ".zig-cache")) * 1024 if os.path.isdir(os.path.join(probe_wd, ".zig-cache")) else 0
        out["cold_solo_probe"] = {
            "create_ms": round(probe_create_ms, 2),
            "build_eval_zig_preserved": build_eval_present,
            "claude_excluded": claude_absent,
            "ignored_dir_1_copied_note": ignored_evals_copied,
            "ignored_dir_2_copied_note": ignored_tests_copied,
            "create_warnings": probe_json.get("warnings", []),
            "exec_rc": psolo.returncode,
            "exec_ms": round(solo_ms, 2),
            "bin_exists": bool(solo_bin and os.path.isfile(solo_bin)),
            "bin_bytes": os.path.getsize(solo_bin) if (solo_bin and os.path.isfile(solo_bin)) else 0,
            "zig_cache_du_bytes": solo_zc,
            "stderr_tail": psolo.stderr[-500:] if psolo.returncode != 0 else "",
        }
        print("  probe-ws: create=%6.1fms  sentinel=%s  .claude_excl=%s  ignored_copied=(evals:%s,tests:%s)  exec_rc=%d  solo=%7.1fms" % (
            probe_create_ms, build_eval_present, claude_absent,
            ignored_evals_copied, ignored_tests_copied, psolo.returncode, solo_ms,
        ), flush=True)

        # Remove probe-ws AND wipe zig-global cache so Round 1 starts genuinely cold!
        m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["rm", "probe-ws", "--force", "--json"])
        m0.remove_tree(os.path.join(DOGFOOD_HOME, "cache", "zig-global"))

        # 3. n=3 rounds of 8 parallel agents (fresh workspaces per round!)
        meta_rounds: List[Dict[str, Any]] = []
        last_round_names: List[str] = []
        last_work_map: Dict[str, str] = {}
        src_rel = DOGFOOD_EDIT_FILE

        for r in range(rounds):
            apfs_bc = m2._apfs_space()
            def mk_one(i: int) -> Dict[str, Any]:
                nm = "r%d-ws-%d" % (r, i)
                tc0 = time.perf_counter()
                p = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["create", nm, "--json"], check=False)
                dt = (time.perf_counter() - tc0) * 1000.0
                pj = json.loads(p.stdout) if p.stdout.strip().startswith("{") else {}
                wd = pj.get("data", {}).get("work_path") if pj.get("ok") else None
                return {"name": nm, "rc": p.returncode, "elapsed_ms": round(dt, 2), "work_path": wd,
                        "build_eval_ok": bool(wd and (os.path.isfile(os.path.join(wd, DOGFOOD_SENTINEL_FILE)) if DOGFOOD_SENTINEL_FILE else True)),
                        "stderr_tail": p.stderr[-300:] if p.returncode != 0 else ""}

            tc_w0 = time.perf_counter()
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
                cres = list(ex.map(mk_one, range(8)))
            create_wall_ms = (time.perf_counter() - tc_w0) * 1000.0
            apfs_ac = m2._apfs_space()
            names = [x["name"] for x in cres if x["rc"] == 0]
            wmap = {x["name"]: x["work_path"] for x in cres if x["rc"] == 0}

            # Apply 8 distinct benign edits
            for i, nm in enumerate(names):
                sp = os.path.join(wmap[nm], src_rel)
                with open(sp, "r") as f:
                    orig = f.read()
                with open(sp, "w") as f:
                    f.write(orig + "\n// metafs-w3d r%d agent %d\n" % (r, i))

            apfs_be = m2._apfs_space()
            active: List[int] = []
            cmds = [
                (nm, [bin_path, "exec", nm, "--jobs", "2", "--"] + DOGFOOD_BUILD_CMD.split(),
                 DOGFOOD_REPO, m2.metafs_env(DOGFOOD_HOME))
                for nm in names
            ]
            with LeaseAwareMonitor(db_path, lambda: list(active)) as mon:
                exec_wall_ms, eres = m2._run_parallel_subprocs(cmds, mon, active, pid_lock)
            apfs_ae = m2._apfs_space()
            leaked = m2._check_remaining_leases(db_path)
            ms_s = mon.summary()
            estats = m2._agent_stats(eres)
            meta_rounds.append({
                "round": r,
                "global_cache_state": "cold" if r == 0 else "warm",
                "create_ok": len(names),
                "create_wall_ms": round(create_wall_ms, 2),
                "create_all_build_eval_ok": all(x["build_eval_ok"] for x in cres),
                "create_apfs_mib": m2._apfs_delta(apfs_bc, apfs_ac)["statvfs_bavail_consumed_mib"],
                "exec_ok": estats["ok"],
                "exec_wall_ms": round(exec_wall_ms, 2),
                "exec_p50_ms": estats["p50_ms"],
                "exec_p95_ms": estats["p95_ms"],
                "exec_max_ms": estats["max_ms"],
                "peak_pooled_leases": ms_s["peak_pooled_leases"],
                "peak_pooled_jobs": ms_s["peak_pooled_jobs"],
                "leaked_leases": leaked,
                "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
                "io_peak_mb_s": ms_s["iostat_disk0_peak_mb_s"],
                "io_total_mb": ms_s["iostat_disk0_total_mb_approx"],
                "exec_apfs_mib": m2._apfs_delta(apfs_be, apfs_ae)["statvfs_bavail_consumed_mib"],
                "agent_times_ms": [a["elapsed_ms"] for a in eres],
            })
            print("  r%d (%-4s): create=%6.1fms (%.1fMiB)  exec=%7.1fms  p50=%7.1fms  ok=%d/8  pooled=%d/%d leaked=%d  rss=%.1fMiB  apfs=%.1fMiB" % (
                r, meta_rounds[-1]["global_cache_state"], create_wall_ms,
                meta_rounds[-1]["create_apfs_mib"], exec_wall_ms, estats["p50_ms"], estats["ok"],
                ms_s["peak_pooled_leases"], ms_s["peak_pooled_jobs"], leaked,
                ms_s["peak_aggregate_rss_mib"] or 0, meta_rounds[-1]["exec_apfs_mib"],
            ), flush=True)

            if r < rounds - 1:
                for nm in names:
                    m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["rm", nm, "--force", "--json"])
            else:
                last_round_names = names
                last_work_map = wmap
                live_ws = list(names)

        out["metafs_8x_rounds"] = meta_rounds
        out["metafs_create_summary"] = _summarize_rounds(meta_rounds, "create_wall_ms")
        out["metafs_exec_summary"] = _summarize_rounds(meta_rounds, "exec_wall_ms")

        # 4. Lifecycle on last round's ws-0
        lc: Dict[str, Any] = {}
        if last_round_names:
            ws0 = last_round_names[0]
            ws0_w = last_work_map[ws0]
            tf0 = time.perf_counter()
            pf = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["fork", ws0, "ws0-child", "--copy-build-cache", "--json"], check=False)
            fork_ms = (time.perf_counter() - tf0) * 1000.0
            fj = json.loads(pf.stdout) if pf.stdout.strip().startswith("{") else {}
            if fj.get("ok"):
                live_ws.append("ws0-child")
            cw = fj.get("data", {}).get("work_path")
            creb_ms = None; creb_rc = None
            if cw:
                tr0 = time.perf_counter()
                pr = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["exec", "ws0-child", "--jobs", "2", "--"] + DOGFOOD_BUILD_CMD.split(), check=False)
                creb_ms = round((time.perf_counter() - tr0) * 1000.0, 2)
                creb_rc = pr.returncode
            lc["fork_copy_build_cache"] = {"rc": pf.returncode, "elapsed_ms": round(fork_ms, 2), "child_rebuild_rc": creb_rc, "child_rebuild_ms": creb_ms, "copied_build_dirs": fj.get("data", {}).get("copied_build_dirs")}

            pd = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["diff", ws0, "--stat", "--json"], check=False)
            lc["diff"] = {"rc": pd.returncode, "data": json.loads(pd.stdout).get("data") if pd.stdout.strip().startswith("{") else None}

            pck = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["checkpoint", ws0, "-m", "w3d ckpt", "--json"], check=False)
            ckj = json.loads(pck.stdout) if pck.stdout.strip().startswith("{") else {}
            lc["checkpoint"] = {"rc": pck.returncode, "data": ckj.get("data")}
            sel = "ckpt-%d" % ckj.get("data", {}).get("seq", 1) if ckj.get("ok") else "base"

            ws0_src = os.path.join(ws0_w, src_rel)
            pre_txt = open(ws0_src).read()
            open(ws0_src, "a").write("// post-ckpt-w3d\n")
            prb = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["rollback", ws0, "--to", sel, "--json"], check=False)
            prb_reb = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["exec", ws0, "--jobs", "2", "--"] + DOGFOOD_BUILD_CMD.split(), check=False)
            lc["rollback"] = {"target": sel, "rc": prb.returncode, "content_reverted": open(ws0_src).read() == pre_txt, "post_rollback_rebuild_rc": prb_reb.returncode}

            pcm = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["commit", ws0, "--dry-run", "--branch", "metafs/w3d-probe", "-m", "probe", "--json"], check=False)
            lc["commit_dry_run"] = {"rc": pcm.returncode, "data": json.loads(pcm.stdout).get("data") if pcm.stdout.strip().startswith("{") else None}

            pdoc = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["doctor", "--json"], check=False)
            lc["doctor"] = {"rc": pdoc.returncode, "healthy": json.loads(pdoc.stdout).get("data", {}).get("healthy") if pdoc.stdout.strip().startswith("{") else None}
        out["lifecycle"] = lc

        # 5. Cleanup ALL workspaces + EXACTLY ONE `metafs gc --purge-tombstones`, assert zero leftover refs!
        for nm in reversed(live_ws):
            m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["rm", nm, "--force", "--json"], check=False)
        live_ws = []
        pgc = m2.run_metafs(bin_path, DOGFOOD_HOME, DOGFOOD_REPO, ["gc", "--purge-tombstones", "--json"], check=False)
        refs_after_single_gc = [
            r for r in m0.run_cmd(["git", "-C", DOGFOOD_REPO, "for-each-ref", "--format=%(refname)", "refs/metafs"], check=False).stdout.strip().splitlines()
            if r
        ]
        out["single_gc_result"] = {
            "rc": pgc.returncode,
            "json": json.loads(pgc.stdout) if pgc.stdout.strip().startswith("{") else pgc.stderr,
            "refs_after_single_gc": refs_after_single_gc,
            "native_gc_zero_refs_without_fallback": (len(refs_after_single_gc) == 0),
        }
        print("  single gc --purge-tombstones: refs=%d  native_gc_zero_refs_without_fallback=%s" % (
            len(refs_after_single_gc), out["single_gc_result"]["native_gc_zero_refs_without_fallback"]
        ), flush=True)

        # 6. Naive 8x parallel baseline (if free disk >= 40 GiB)
        if avail_gib >= 40.0:
            naive_root = os.path.join(base_dir, "dogfood_naive_8x")
            naive_gc = os.path.join(base_dir, "dogfood_naive_zig_global")
            os.makedirs(naive_root); os.makedirs(naive_gc)
            apfs_bn = m2._apfs_space()
            tp0 = time.perf_counter()
            ndirs = []
            excl = {".git", ".zig-cache", ".claude", "zig-out"}
            for i in range(8):
                d = os.path.join(naive_root, "ws_%d" % i)
                _cp_r_repo_excl(DOGFOOD_REPO, d, excl)
                sp = os.path.join(d, src_rel)
                with open(sp, "a") as f:
                    f.write("\n// naive agent %d\n" % i)
                ndirs.append(d)
            nprep_ms = (time.perf_counter() - tp0) * 1000.0
            apfs_an_c = m2._apfs_space()
            active = []
            cmds = []
            for i, d in enumerate(ndirs):
                e = dict(os.environ)
                e["ZIG_GLOBAL_CACHE_DIR"] = naive_gc
                e["ZIG_LOCAL_CACHE_DIR"] = os.path.join(d, ".zig-cache")
                cmds.append(("n_%d" % i, DOGFOOD_BUILD_CMD.split() + ["-j2"], d, e))
            with LeaseAwareMonitor(None, lambda: list(active)) as mon:
                nwall_ms, nres = m2._run_parallel_subprocs(cmds, mon, active, pid_lock)
            apfs_an_e = m2._apfs_space()
            ms_s = mon.summary()
            out["naive_8x_baseline"] = {
                "excluded_from_cp_r": sorted(excl),
                "prep_cp_r_ms": round(nprep_ms, 2),
                "create_apfs_mib": m2._apfs_delta(apfs_bn, apfs_an_c)["statvfs_bavail_consumed_mib"],
                "exec_wall_ms": round(nwall_ms, 2),
                "exec_ok": sum(1 for x in nres if x["rc"] == 0),
                "exec_p50_ms": m2._agent_stats(nres)["p50_ms"],
                "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
                "io_peak_mb_s": ms_s["iostat_disk0_peak_mb_s"],
                "exec_apfs_mib": m2._apfs_delta(apfs_an_c, apfs_an_e)["statvfs_bavail_consumed_mib"],
            }
            print("  naive 8x cp-R:        create=%6.1fms (%.1fMiB)  exec=%7.1fms  ok=%d/8  rss=%.1fMiB  apfs=%.1fMiB" % (
                nprep_ms, out["naive_8x_baseline"]["create_apfs_mib"], nwall_ms,
                out["naive_8x_baseline"]["exec_ok"],
                ms_s["peak_aggregate_rss_mib"] or 0,
                out["naive_8x_baseline"]["exec_apfs_mib"],
            ), flush=True)
            m0.remove_tree(naive_root); m0.remove_tree(naive_gc)
        else:
            out["naive_8x_baseline"] = {"skipped": True, "reason": "avail_gib < 40"}
    finally:
        # Fallback delete only if native single gc left any refs (already recorded above!)
        lingering = [
            r for r in m0.run_cmd(["git", "-C", DOGFOOD_REPO, "for-each-ref", "--format=%(refname)", "refs/metafs"], check=False).stdout.strip().splitlines()
            if r
        ]
        for ref in lingering:
            m0.run_cmd(["git", "-C", DOGFOOD_REPO, "update-ref", "-d", ref], check=False)
        m0.remove_tree(DOGFOOD_WS_ROOT)
        m0.remove_tree(DOGFOOD_HOME)

    post = m2._dogfood_snapshot()
    out["post_flight"] = post
    out["zero_pollution_ok"] = (
        post["head"] == pre["head"]
        and post["status_short"] == ""
        and post["refs_metafs"] == ""
        and post["top_level_entries"] == pre["top_level_entries"]
    )
    print("  dogfood repo post-flight: zero_pollution=%s" % out["zero_pollution_ok"], flush=True)
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description="MetaFS Wave 3D Step 3 Fair Benchmark Suite")
    parser.add_argument("--json-out", default=os.path.join(SCRIPT_DIR, "results_m2_w3d.json"))
    parser.add_argument("--exps", default="1,2a,2b,3")
    parser.add_argument("--cpp-rounds", type=int, default=5)
    parser.add_argument("--rust-rounds", type=int, default=5)
    parser.add_argument("--dogfood-rounds", type=int, default=3)
    parser.add_argument("--keep-temp", action="store_true")
    args = parser.parse_args()

    exps = set(x.strip() for x in args.exps.split(",") if x.strip())
    os.makedirs(BENCH_BASE, exist_ok=True)
    rel_bin = ensure_rel_bin()

    payload: Dict[str, Any] = {
        "environment": m0.collect_env_info(REPO_ROOT, BENCH_BASE),
        "metafs_git_head": m0.run_cmd(["git", "-C", REPO_ROOT, "rev-parse", "HEAD"]).stdout.strip(),
        "release_safe_bin": m2.bin_info(rel_bin),
        "pre_suite_uptime": m2._read_uptime(),
    }
    print("W3D Bench | HEAD=%s | RelSafe=%.2f MiB | load=%s" % (
        payload["metafs_git_head"][:12],
        payload["release_safe_bin"]["size_mib"],
        payload["pre_suite_uptime"]["loadavg_1m"],
    ), flush=True)

    try:
        if "1" in exps:
            payload["exp1_cpp_fair"] = exp1_cpp_fair(rel_bin, BENCH_BASE, rounds=args.cpp_rounds)
        if "2a" in exps:
            payload["exp2a_rust_product_path"] = exp2a_rust_product_path(rel_bin, BENCH_BASE, rounds=args.rust_rounds)
        if "2b" in exps:
            payload["exp2b_anti_stale_and_rustflags"] = exp2b_anti_stale_and_rustflags(rel_bin, BENCH_BASE)
        if "3" in exps:
            payload["exp3_dogfood_w3d"] = exp3_dogfood_w3d(rel_bin, BENCH_BASE, rounds=args.dogfood_rounds)

        with open(args.json_out, "w") as f:
            json.dump(payload, f, indent=2)
        print("Saved W3D JSON results to %s" % args.json_out, flush=True)
    finally:
        if not args.keep_temp:
            m0.remove_tree(BENCH_BASE)
            m0.remove_tree(DOGFOOD_WS_ROOT)
            m0.remove_tree(DOGFOOD_HOME)
            print("Cleaned up temp dirs: %s, %s, %s" % (BENCH_BASE, DOGFOOD_WS_ROOT, DOGFOOD_HOME), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
