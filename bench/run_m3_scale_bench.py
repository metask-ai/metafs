#!/usr/bin/env python3
"""MetaFS M3 Batch 1 Step 3 (Track A) scale, anti-stale & fair cp -cR baseline suite.

Tests commit 5e7fcb27b7b395d75002573505495261d41d2ea7 (main) using a ReleaseSafe
binary built at /private/tmp/metafs-m3-bench/rel-out/bin/metafs (never touches
repo zig-out/bin/metafs; deletes all temp dirs in finally:).

Experiments:
  10k       : 10,000 source files (n=5): real `metafs create` comparing
              Method B (default, assert used_method_b=True) vs forced Method A
              (--from separate clone, assert used_method_b=False), checking
              P95 < 1.0 s; plus 10 concurrent `metafs create` measuring APFS
              physical delta (< 1.5x single logical tree) and 0 SQLITE_BUSY.
  50k       : 50,000 source files (n=5, 10 modified files per round): real
              `metafs diff --stat` (P95 < 60 ms), `metafs checkpoint`
              (P95 < 150 ms), and `metafs rollback --to base`.
  stale     : 4-case anti-stale matrix via real `metafs` (C++ CMake+Ninja):
              (1) equal timestamp, (2) future artifact mtime,
              (3) deleted header (restore + remove), (4) interrupted/corrupt build.
              Plus fast Rust & Zig future-artifact-mtime sanity checks.
  metacodes : Fair n=3 APFS `cp -cR` 8x baseline on /Users/david/prj/cc-t2z/metacodes
              (exact Wave 3D exclusion set: .git, .zig-cache, .claude, zig-out) +
              1 round of 8x `zig build sandbox:helper -j2`, with strict zero-pollution
              pre/post assertions on HEAD, status, refs/metafs, and top-level entries.

Stdlib-only Python 3.9.6 compatible.
"""

import argparse
import concurrent.futures
import errno
import json
import os
import shutil
import statistics
import subprocess
import sys
import threading
import time
from typing import Any, Dict, List, Optional, Sequence, Tuple

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import run_m0_bench as m0  # noqa: E402
import run_m2_bench as m2  # noqa: E402

REPO_ROOT = "/Users/david/prj/Metafs"
BENCH_BASE = "/private/tmp/metafs-m3-bench"
REL_PREFIX = os.path.join(BENCH_BASE, "rel-out")
REL_BIN = os.path.join(REL_PREFIX, "bin", "metafs")
DOGFOOD_REPO = "/Users/david/prj/cc-t2z/metacodes"
EXPECTED_METACODES_HEAD = "4cf1b35ffe54257104ddf70942ba73f766e48693"


def ensure_rel_bin() -> str:
    if not os.path.isfile(REL_BIN):
        os.makedirs(REL_PREFIX, exist_ok=True)
        m0.run_cmd(
            ["zig", "build", "-Doptimize=ReleaseSafe", "--prefix", REL_PREFIX],
            cwd=REPO_ROOT,
        )
    return REL_BIN


def _safe_rmtree(path: str) -> None:
    """Remove a directory tree tolerating ENOENT/ENOTEMPTY races (e.g. background `git gc --auto`)."""
    if not os.path.lexists(path):
        return

    def _onerr(fn: Any, p: str, exc: Any) -> None:
        err = exc[1]
        if isinstance(err, OSError) and err.errno in (errno.ENOENT, errno.ENOTEMPTY):
            return
        raise err

    for attempt in range(8):
        if not os.path.lexists(path):
            return
        try:
            shutil.rmtree(path, onerror=_onerr)
        except OSError as err:
            if err.errno not in (errno.ENOENT, errno.ENOTEMPTY):
                raise
        if not os.path.lexists(path):
            return
        time.sleep(0.25 * (attempt + 1))
    if os.path.lexists(path):
        subprocess.run(["/bin/rm", "-rf", path], check=False)


def _run_metafs_timed(
    bin_path: str,
    home_dir: str,
    cwd: str,
    args: Sequence[str],
    extra_env: Optional[Dict[str, str]] = None,
    check: bool = True,
) -> Tuple[float, subprocess.CompletedProcess, Optional[Dict[str, Any]]]:
    t0 = time.perf_counter()
    proc = m2.run_metafs(bin_path, home_dir, cwd, args, extra_env=extra_env, check=check)
    wall_ms = (time.perf_counter() - t0) * 1000.0
    parsed = None
    out_s = (proc.stdout or "").strip()
    if out_s.startswith("{"):
        try:
            parsed = json.loads(out_s)
        except Exception:
            parsed = None
    return wall_ms, proc, parsed


def _refs_metafs(repo_dir: str) -> List[str]:
    p = m0.run_cmd(
        ["git", "-C", repo_dir, "for-each-ref", "--format=%(refname)", "refs/metafs"],
        check=False,
    )
    return [ln for ln in p.stdout.strip().splitlines() if ln]


def _host_git_state(repo_dir: str) -> Dict[str, Any]:
    head = m0.run_cmd(["git", "-C", repo_dir, "rev-parse", "HEAD"], check=False).stdout.strip()
    status = m0.run_cmd(["git", "-C", repo_dir, "status", "--short"], check=False).stdout.strip()
    refs = _refs_metafs(repo_dir)
    return {"head": head, "status_short": status, "refs_metafs": refs}


def _logical_bytes_excl(root: str, excl: set) -> Tuple[int, int]:
    files = 0
    total = 0
    with os.scandir(root) as it:
        top_entries = list(it)
    stack: List[str] = []
    for e in top_entries:
        if e.name in excl:
            continue
        if e.is_dir(follow_symlinks=False):
            stack.append(e.path)
        else:
            st = e.stat(follow_symlinks=False)
            files += 1
            total += st.st_size
    while stack:
        cur = stack.pop()
        with os.scandir(cur) as it:
            for e in it:
                if e.is_dir(follow_symlinks=False):
                    stack.append(e.path)
                else:
                    st = e.stat(follow_symlinks=False)
                    files += 1
                    total += st.st_size
    return files, total


def _rm_all_and_gc(
    bin_path: str,
    home_dir: str,
    repo_dir: str,
    ws_names: Sequence[str],
) -> Dict[str, Any]:
    rm_failures: List[Dict[str, Any]] = []
    for name in ws_names:
        _, p, _ = _run_metafs_timed(
            bin_path, home_dir, repo_dir, ["rm", name, "--force", "--json"], check=False
        )
        if p.returncode != 0:
            rm_failures.append({"name": name, "rc": p.returncode, "stderr": p.stderr[-300:]})
    gc_ms, gc_p, gc_j = _run_metafs_timed(
        bin_path, home_dir, repo_dir, ["gc", "--purge-tombstones", "--json"], check=False
    )
    refs_left = _refs_metafs(repo_dir)
    return {
        "rm_failures": rm_failures,
        "gc_rc": gc_p.returncode,
        "gc_wall_ms": round(gc_ms, 2),
        "gc_data": gc_j.get("data") if isinstance(gc_j, dict) else gc_p.stderr[-300:],
        "refs_after_single_gc": refs_left,
        "zero_refs_after_single_gc": len(refs_left) == 0,
    }


def _cp_cr_repo_excl(src: str, dst: str, excl: set) -> None:
    os.makedirs(dst, exist_ok=True)
    entries = [os.path.join(src, e) for e in os.listdir(src) if e not in excl]
    if entries:
        m0.run_cmd(["/bin/cp", "-cR"] + entries + [dst])


def exp_10k_create(bin_path: str, base_dir: str, rounds: int = 5) -> Dict[str, Any]:
    print("[10k] Generating 10,000-file synthetic repo ...", flush=True)
    exp_dir = os.path.join(base_dir, "exp_10k")
    _safe_rmtree(exp_dir)
    repo = os.path.join(exp_dir, "repo")
    home = os.path.join(exp_dir, "home")
    ws_root = os.path.join(exp_dir, "ws_root")
    from_copy = os.path.join(exp_dir, "from_copy")
    info = m0.create_synthetic_repo(repo, 10000, seed=42)
    os.makedirs(home)
    os.makedirs(ws_root)

    # Single cloned source tree size (excludes .git and build/, matching MetaFS clone rules)
    cloned_file_count, cloned_logical_bytes = _logical_bytes_excl(repo, {".git", "build"})
    pre_git = _host_git_state(repo)

    init_ms, init_p, init_j = _run_metafs_timed(
        bin_path,
        home,
        repo,
        ["init", "--ws-root", ws_root, "--adapters", "cpp,rust,zig", "--json"],
    )
    out: Dict[str, Any] = {
        "rounds": rounds,
        "repo_stats": {
            "src_count": info["src_count"],
            "src_logical_mib": round(info["src_logical_bytes"] / (1024 ** 2), 2),
            "build_count": info["build_count"],
            "build_logical_mib": round(info["build_logical_bytes"] / (1024 ** 2), 2),
            "git_logical_mib": round(info["git_logical_bytes"] / (1024 ** 2), 2),
            "single_cloned_tree_files": cloned_file_count,
            "single_cloned_tree_logical_bytes": cloned_logical_bytes,
            "single_cloned_tree_logical_mib": round(cloned_logical_bytes / (1024 ** 2), 2),
            "head_sha": info["head_sha"],
        },
        "init_wall_ms": round(init_ms, 2),
        "init_data": init_j.get("data") if init_j else None,
        "pre_uptime": m2._read_uptime(),
    }

    # Method B (n=5, default create, assert used_method_b == True)
    print("[10k] Running Method B create (n=%d) ..." % rounds, flush=True)
    b_wall: List[float] = []
    b_internal: List[float] = []
    b_flags: List[bool] = []
    b_names: List[str] = []
    b_warnings: List[Any] = []
    for i in range(rounds):
        name = "ws-b-%d" % i
        b_names.append(name)
        wms, p, j = _run_metafs_timed(bin_path, home, repo, ["create", name, "--json"])
        assert j is not None and j.get("ok") is True, "Method B create failed: %s" % p.stdout
        d = j["data"]
        b_wall.append(wms)
        b_internal.append(float(d["duration_ms"]))
        b_flags.append(bool(d["used_method_b"]))
        if j.get("warnings"):
            b_warnings.append(j["warnings"])
    b_gc = _rm_all_and_gc(bin_path, home, repo, b_names)
    out["method_b"] = {
        "wall_ms": m0.summarize_ms(b_wall),
        "internal_duration_ms": m0.summarize_ms(b_internal),
        "used_method_b_flags": b_flags,
        "all_used_method_b": all(b_flags),
        "target_p95_lt_1000ms": m0.percentile(b_wall, 95.0) < 1000.0,
        "warnings": b_warnings,
        "cleanup": b_gc,
    }
    print(
        "  Method B: med=%.1fms  p95=%.1fms  internal_p95=%.1fms  all_method_b=%s  refs_after_gc=%d"
        % (
            out["method_b"]["wall_ms"]["median_ms"],
            out["method_b"]["wall_ms"]["p95_ms"],
            out["method_b"]["internal_duration_ms"]["p95_ms"],
            out["method_b"]["all_used_method_b"],
            len(b_gc["refs_after_single_gc"]),
        ),
        flush=True,
    )

    # Method A (n=5, forced --from separate clone without .git, assert used_method_b == False)
    print("[10k] Preparing --from clone and running Method A create (n=%d) ..." % rounds, flush=True)
    m0.clone_dir_shortcircuit(repo, from_copy, {".git"})
    a_wall: List[float] = []
    a_internal: List[float] = []
    a_flags: List[bool] = []
    a_names: List[str] = []
    a_warnings: List[Any] = []
    for i in range(rounds):
        name = "ws-a-%d" % i
        a_names.append(name)
        wms, p, j = _run_metafs_timed(
            bin_path, home, repo, ["create", name, "--from", from_copy, "--json"]
        )
        assert j is not None and j.get("ok") is True, "Method A create failed: %s" % p.stdout
        d = j["data"]
        a_wall.append(wms)
        a_internal.append(float(d["duration_ms"]))
        a_flags.append(bool(d["used_method_b"]))
        if j.get("warnings"):
            a_warnings.append(j["warnings"])
    a_gc = _rm_all_and_gc(bin_path, home, repo, a_names)
    _safe_rmtree(from_copy)
    out["method_a_forced_from"] = {
        "wall_ms": m0.summarize_ms(a_wall),
        "internal_duration_ms": m0.summarize_ms(a_internal),
        "used_method_b_flags": a_flags,
        "all_used_method_a": all(not fl for fl in a_flags),
        "target_p95_lt_1000ms": m0.percentile(a_wall, 95.0) < 1000.0,
        "warnings": a_warnings,
        "cleanup": a_gc,
    }
    print(
        "  Method A (--from): med=%.1fms  p95=%.1fms  internal_p95=%.1fms  all_method_a=%s  refs_after_gc=%d"
        % (
            out["method_a_forced_from"]["wall_ms"]["median_ms"],
            out["method_a_forced_from"]["wall_ms"]["p95_ms"],
            out["method_a_forced_from"]["internal_duration_ms"]["p95_ms"],
            out["method_a_forced_from"]["all_used_method_a"],
            len(a_gc["refs_after_single_gc"]),
        ),
        flush=True,
    )

    # 10 concurrent creates
    print("[10k] Running 10 concurrent `metafs create` + APFS delta ...", flush=True)
    n_conc = 10
    conc_names = ["ws-c-%d" % i for i in range(n_conc)]
    apfs_before = m2._apfs_space()
    load_pre = m2._read_uptime()

    def _create_one(name: str) -> Dict[str, Any]:
        wms, p, j = _run_metafs_timed(
            bin_path, home, repo, ["create", name, "--json"], check=False
        )
        combined = (p.stdout or "") + "\n" + (p.stderr or "")
        busy = ("SQLITE_BUSY" in combined) or ("database is locked" in combined.lower())
        d = j.get("data", {}) if isinstance(j, dict) else {}
        return {
            "name": name,
            "rc": p.returncode,
            "ok": bool(j.get("ok")) if isinstance(j, dict) else False,
            "wall_ms": round(wms, 2),
            "internal_duration_ms": d.get("duration_ms"),
            "used_method_b": d.get("used_method_b"),
            "work_path": d.get("work_path"),
            "sqlite_busy": busy,
            "stderr_tail": p.stderr[-300:] if p.returncode != 0 else "",
        }

    t_conc0 = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=n_conc) as ex:
        conc_results = list(ex.map(_create_one, conc_names))
    conc_wall_ms = (time.perf_counter() - t_conc0) * 1000.0
    apfs_after = m2._apfs_space()
    load_post = m2._read_uptime()
    apfs_d = m2._apfs_delta(apfs_before, apfs_after)

    # Measure du overcount across the 10 work/ dirs + ws_root (includes external indexes/DB caveat)
    work_du_kb_sum = 0
    for r in conc_results:
        wp = r.get("work_path")
        if wp and os.path.isdir(wp):
            work_du_kb_sum += m0.dir_du_kb(wp)
    work_du_bytes_sum = work_du_kb_sum * 1024
    home_du_bytes = m0.dir_du_kb(home) * 1024
    bavail_ratio = apfs_d["statvfs_bavail_consumed_bytes"] / float(cloned_logical_bytes)
    diskutil_ratio = (
        apfs_d["diskutil_volume_used_delta_bytes"] / float(cloned_logical_bytes)
        if apfs_d["diskutil_volume_used_delta_bytes"] is not None
        else None
    )
    du_ratio = work_du_bytes_sum / float(cloned_logical_bytes)

    mid_git = _host_git_state(repo)
    conc_gc = _rm_all_and_gc(bin_path, home, repo, conc_names)
    post_git = _host_git_state(repo)

    sqlite_busy_count = sum(1 for r in conc_results if r["sqlite_busy"])
    ok_count = sum(1 for r in conc_results if r["rc"] == 0 and r["ok"])
    method_b_count = sum(1 for r in conc_results if r["used_method_b"] is True)
    conc_walls = [r["wall_ms"] for r in conc_results]

    out["concurrent_10x"] = {
        "n": n_conc,
        "ok_count": ok_count,
        "used_method_b_count": method_b_count,
        "sqlite_busy_count": sqlite_busy_count,
        "total_wall_ms": round(conc_wall_ms, 2),
        "per_create_wall_ms": m0.summarize_ms(conc_walls),
        "apfs_delta": apfs_d,
        "apfs_bavail_ratio_vs_single_logical_tree": round(bavail_ratio, 3),
        "apfs_diskutil_ratio_vs_single_logical_tree": round(diskutil_ratio, 3) if diskutil_ratio is not None else None,
        "target_apfs_lt_1_5x": bavail_ratio < 1.5,
        "du_work_sum_mib": round(work_du_bytes_sum / (1024 ** 2), 2),
        "du_work_sum_ratio_vs_single_logical_tree": round(du_ratio, 3),
        "du_home_mib": round(home_du_bytes / (1024 ** 2), 2),
        "du_caveat": "macOS du sums st_blocks per directory entry and double-counts APFS shared clonefile extents; use statvfs/diskutil for physical delta (noting background APFS reclaim noise).",
        "host_git_mid_refs_count": len(mid_git["refs_metafs"]),
        "host_head_unchanged": (pre_git["head"] == mid_git["head"] == post_git["head"]),
        "host_status_clean": (pre_git["status_short"] == "" and mid_git["status_short"] == "" and post_git["status_short"] == ""),
        "load_pre": load_pre,
        "load_post": load_post,
        "cleanup": conc_gc,
        "per_workspace": conc_results,
    }
    print(
        "  10x concurrent: ok=%d/10  method_b=%d/10  busy=%d  wall=%.1fms  apfs_bavail=%.2fMiB (%.3fx)  diskutil=%.2fMiB  du=%.2fMiB (%.2fx)  refs_after_gc=%d"
        % (
            ok_count,
            method_b_count,
            sqlite_busy_count,
            conc_wall_ms,
            apfs_d["statvfs_bavail_consumed_mib"],
            bavail_ratio,
            apfs_d["diskutil_volume_used_delta_mib"] if apfs_d["diskutil_volume_used_delta_mib"] is not None else -1,
            work_du_bytes_sum / (1024 ** 2),
            du_ratio,
            len(conc_gc["refs_after_single_gc"]),
        ),
        flush=True,
    )

    _safe_rmtree(exp_dir)
    return out


def exp_50k_state(bin_path: str, base_dir: str, rounds: int = 5) -> Dict[str, Any]:
    print("[50k] Generating 50,000-file synthetic repo ...", flush=True)
    exp_dir = os.path.join(base_dir, "exp_50k")
    _safe_rmtree(exp_dir)
    repo = os.path.join(exp_dir, "repo")
    home = os.path.join(exp_dir, "home")
    ws_root = os.path.join(exp_dir, "ws_root")
    t_gen0 = time.perf_counter()
    info = m0.create_synthetic_repo(repo, 50000, seed=99)
    gen_s = time.perf_counter() - t_gen0
    os.makedirs(home)
    os.makedirs(ws_root)

    init_ms, _, _ = _run_metafs_timed(
        bin_path,
        home,
        repo,
        ["init", "--ws-root", ws_root, "--adapters", "cpp,rust,zig", "--json"],
    )
    create_ms, cp, cj = _run_metafs_timed(
        bin_path, home, repo, ["create", "ws-50k", "--json"]
    )
    assert cj is not None and cj.get("ok") is True, "50k create failed: %s" % cp.stdout
    work_path = cj["data"]["work_path"]
    print(
        "  50k repo gen=%.1fs  init=%.1fms  create=%.1fms (used_method_b=%s)"
        % (gen_s, init_ms, create_ms, cj["data"]["used_method_b"]),
        flush=True,
    )

    diff_walls: List[float] = []
    ckpt_walls: List[float] = []
    rb_walls: List[float] = []
    iter_details: List[Dict[str, Any]] = []
    src_files = info["source_files"]

    for r in range(rounds):
        batch = src_files[r * 10 : (r + 1) * 10]
        marker = "// m3-50k-edit iter=%d\n" % r
        for rel in batch:
            fp = os.path.join(work_path, rel)
            with open(fp, "a") as f:
                f.write(marker)

        d_ms, dp, dj = _run_metafs_timed(
            bin_path, home, repo, ["diff", "ws-50k", "--stat", "--json"]
        )
        assert dj is not None and dj.get("ok") is True, "diff failed: %s" % dp.stdout
        d_files_changed = dj["data"].get("files_changed")

        c_ms, ckp, ckj = _run_metafs_timed(
            bin_path,
            home,
            repo,
            ["checkpoint", "ws-50k", "-m", "m3-50k-iter-%d" % r, "--json"],
        )
        assert ckj is not None and ckj.get("ok") is True, "checkpoint failed: %s" % ckp.stdout
        ckpt_data = ckj["data"]

        rb_ms, rbp, rbj = _run_metafs_timed(
            bin_path,
            home,
            repo,
            ["rollback", "ws-50k", "--to", "base", "--json"],
        )
        assert rbj is not None and rbj.get("ok") is True, "rollback failed: %s" % rbp.stdout

        # Verify all 10 files actually reverted and diff vs base is clean
        reverted_ok = True
        for rel in batch:
            fp = os.path.join(work_path, rel)
            with open(fp, "r") as f:
                if marker in f.read():
                    reverted_ok = False
                    break
        _, _, post_dj = _run_metafs_timed(
            bin_path, home, repo, ["diff", "ws-50k", "--against", "base", "--stat", "--json"]
        )
        post_changed = post_dj["data"].get("files_changed") if post_dj else None

        diff_walls.append(d_ms)
        ckpt_walls.append(c_ms)
        rb_walls.append(rb_ms)
        iter_details.append({
            "iter": r,
            "diff_wall_ms": round(d_ms, 2),
            "diff_files_changed": d_files_changed,
            "ckpt_wall_ms": round(c_ms, 2),
            "ckpt_seq": ckpt_data.get("seq"),
            "ckpt_unchanged": ckpt_data.get("unchanged"),
            "ckpt_files_changed": ckpt_data.get("files_changed"),
            "rollback_wall_ms": round(rb_ms, 2),
            "reverted_ok": reverted_ok,
            "post_rollback_files_changed": post_changed,
        })
        print(
            "  iter %d: diff=%.2fms (changed=%s)  ckpt=%.2fms (seq=%s, unchanged=%s)  rb=%.2fms (reverted=%s, post_diff=%s)"
            % (
                r,
                d_ms,
                d_files_changed,
                c_ms,
                ckpt_data.get("seq"),
                ckpt_data.get("unchanged"),
                rb_ms,
                reverted_ok,
                post_changed,
            ),
            flush=True,
        )

    cleanup = _rm_all_and_gc(bin_path, home, repo, ["ws-50k"])
    _safe_rmtree(exp_dir)
    out: Dict[str, Any] = {
        "rounds": rounds,
        "modified_per_round": 10,
        "repo_stats": {
            "src_count": info["src_count"],
            "src_logical_mib": round(info["src_logical_bytes"] / (1024 ** 2), 2),
            "build_logical_mib": round(info["build_logical_bytes"] / (1024 ** 2), 2),
            "git_logical_mib": round(info["git_logical_bytes"] / (1024 ** 2), 2),
            "gen_seconds": round(gen_s, 2),
        },
        "init_wall_ms": round(init_ms, 2),
        "create_wall_ms": round(create_ms, 2),
        "create_used_method_b": cj["data"]["used_method_b"],
        "diff_stat_wall_ms": m0.summarize_ms(diff_walls),
        "checkpoint_wall_ms": m0.summarize_ms(ckpt_walls),
        "rollback_wall_ms": m0.summarize_ms(rb_walls),
        "target_diff_p95_lt_60ms": m0.percentile(diff_walls, 95.0) < 60.0,
        "target_ckpt_p95_lt_150ms": m0.percentile(ckpt_walls, 95.0) < 150.0,
        "all_rollbacks_reverted": all(x["reverted_ok"] and x["post_rollback_files_changed"] == 0 for x in iter_details),
        "iterations": iter_details,
        "cleanup": cleanup,
    }
    return out


def _write_stale_cpp_repo(repo_dir: str) -> None:
    os.makedirs(os.path.join(repo_dir, "include"))
    os.makedirs(os.path.join(repo_dir, "src"))
    with open(os.path.join(repo_dir, "CMakeLists.txt"), "w") as f:
        f.write(
            "cmake_minimum_required(VERSION 3.16)\n"
            "project(metafs_stale_probe CXX)\n"
            "set(CMAKE_CXX_STANDARD 17)\n"
            "add_executable(probe src/main.cpp)\n"
            "target_include_directories(probe PRIVATE include)\n"
        )
    with open(os.path.join(repo_dir, "include", "version.h"), "w") as f:
        f.write('#pragma once\n#define PROBE_VERSION "V1_BASE"\n')
    with open(os.path.join(repo_dir, "include", "extra.h"), "w") as f:
        f.write('#pragma once\n#define EXTRA_TAG "OK"\n')
    with open(os.path.join(repo_dir, "src", "main.cpp"), "w") as f:
        f.write(
            '#include <iostream>\n'
            '#include "version.h"\n'
            '#include "extra.h"\n'
            'int main() { std::cout << PROBE_VERSION << ":" << EXTRA_TAG << std::endl; return 0; }\n'
        )
    with open(os.path.join(repo_dir, ".gitignore"), "w") as f:
        f.write("build/\n")
    m2._git_init_and_commit(repo_dir, "stale probe V1_BASE")


def _find_obj_files(build_dir: str) -> List[str]:
    objs: List[str] = []
    if not os.path.isdir(build_dir):
        return objs
    for root, _, files in os.walk(build_dir):
        for fn in files:
            if fn.endswith(".o") or fn.endswith(".obj"):
                objs.append(os.path.join(root, fn))
    return objs


def _set_tree_mtime(root: str, ts: float) -> int:
    count = 0
    for dp, _, files in os.walk(root):
        for fn in files:
            p = os.path.join(dp, fn)
            os.utime(p, (ts, ts))
            count += 1
    return count


def _run_cpp_build_and_probe(bin_path: str, home: str, repo: str, ws: str) -> Dict[str, Any]:
    cmd = "cmake -S . -B build -G Ninja -DCMAKE_CXX_COMPILER=clang++ >/dev/null && cmake --build build >/dev/null && ./build/probe"
    wms, p, _ = _run_metafs_timed(
        bin_path, home, repo, ["exec", ws, "--", "sh", "-c", cmd], check=False
    )
    return {
        "rc": p.returncode,
        "wall_ms": round(wms, 2),
        "stdout": p.stdout.strip(),
        "stderr_tail": p.stderr[-300:].strip() if p.returncode != 0 else "",
    }


def _write_stale_rust_repo(repo_dir: str) -> None:
    os.makedirs(os.path.join(repo_dir, "src"))
    with open(os.path.join(repo_dir, "Cargo.toml"), "w") as f:
        f.write(
            '[package]\nname = "rust_stale_probe"\nversion = "0.1.0"\nedition = "2021"\n'
        )
    with open(os.path.join(repo_dir, "src", "main.rs"), "w") as f:
        f.write('fn main() { println!("RUST_V1_BASE"); }\n')
    with open(os.path.join(repo_dir, ".gitignore"), "w") as f:
        f.write("target/\n")
    m2._git_init_and_commit(repo_dir, "rust stale probe V1")


def _write_stale_zig_repo(repo_dir: str) -> None:
    os.makedirs(os.path.join(repo_dir, "src"))
    with open(os.path.join(repo_dir, "build.zig"), "w") as f:
        f.write(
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
            '}\n'
        )
    with open(os.path.join(repo_dir, "src", "main.zig"), "w") as f:
        f.write(
            'const std = @import("std");\n'
            'pub fn main() void {\n'
            '    std.debug.print("ZIG_V1_BASE\\n", .{});\n'
            '}\n'
        )
    with open(os.path.join(repo_dir, ".gitignore"), "w") as f:
        f.write(".zig-cache/\nzig-out/\n")
    m2._git_init_and_commit(repo_dir, "zig stale probe V1")


def exp_anti_stale_matrix(bin_path: str, base_dir: str) -> Dict[str, Any]:
    print("[stale] Running 4-case anti-stale matrix via real `metafs` (C++ CMake+Ninja) ...", flush=True)
    exp_dir = os.path.join(base_dir, "exp_stale")
    _safe_rmtree(exp_dir)
    repo = os.path.join(exp_dir, "cpp_repo")
    home = os.path.join(exp_dir, "cpp_home")
    ws_root = os.path.join(exp_dir, "cpp_ws_root")
    os.makedirs(home)
    os.makedirs(ws_root)
    _write_stale_cpp_repo(repo)
    _run_metafs_timed(
        bin_path, home, repo, ["init", "--ws-root", ws_root, "--adapters", "cpp", "--json"]
    )
    cases: Dict[str, Any] = {}

    # Case 1: equal_timestamp (coarse 1s integer alignment across src/hdr/obj/exe)
    _, _, cj = _run_metafs_timed(bin_path, home, repo, ["create", "ws-eq", "--json"])
    wp = cj["data"]["work_path"]
    hdr = os.path.join(wp, "include", "version.h")
    with open(hdr, "w") as f:
        f.write('#pragma once\n#define PROBE_VERSION "V2_EDIT"\n')
    _run_metafs_timed(bin_path, home, repo, ["checkpoint", "ws-eq", "-m", "v2", "--json"])
    b_v2 = _run_cpp_build_and_probe(bin_path, home, repo, "ws-eq")
    eq_ts = float(int(time.time()))
    _set_tree_mtime(os.path.join(wp, "build"), eq_ts)
    os.utime(hdr, (eq_ts, eq_ts))
    os.utime(os.path.join(wp, "src", "main.cpp"), (eq_ts, eq_ts))
    exe_mtime_before = os.stat(os.path.join(wp, "build", "probe")).st_mtime
    _, _, rbj = _run_metafs_timed(bin_path, home, repo, ["rollback", "ws-eq", "--to", "base", "--json"])
    hdr_mtime_after = os.stat(hdr).st_mtime
    b_after = _run_cpp_build_and_probe(bin_path, home, repo, "ws-eq")
    cases["equal_timestamp"] = {
        "v2_build": b_v2,
        "aligned_eq_ts": eq_ts,
        "exe_mtime_before_rb": exe_mtime_before,
        "hdr_mtime_after_rb": hdr_mtime_after,
        "hdr_bumped_gt_exe": hdr_mtime_after > exe_mtime_before,
        "rollback_data": rbj.get("data") if rbj else None,
        "post_rollback_build": b_after,
        "passed": (b_v2["rc"] == 0 and b_v2["stdout"] == "V2_EDIT:OK" and b_after["rc"] == 0 and b_after["stdout"] == "V1_BASE:OK"),
    }
    print("  1. equal_timestamp:      stdout=%r  bumped=%s  pass=%s" % (
        b_after["stdout"], cases["equal_timestamp"]["hdr_bumped_gt_exe"], cases["equal_timestamp"]["passed"]
    ), flush=True)

    # Case 2: future_artifact_mtime (push build/ +120s into the future)
    _, _, cj = _run_metafs_timed(bin_path, home, repo, ["create", "ws-fut", "--json"])
    wp = cj["data"]["work_path"]
    hdr = os.path.join(wp, "include", "version.h")
    with open(hdr, "w") as f:
        f.write('#pragma once\n#define PROBE_VERSION "V2_FUTURE"\n')
    _run_metafs_timed(bin_path, home, repo, ["checkpoint", "ws-fut", "-m", "v2", "--json"])
    b_v2 = _run_cpp_build_and_probe(bin_path, home, repo, "ws-fut")
    fut_ts = float(int(time.time()) + 120)
    touched_fut = _set_tree_mtime(os.path.join(wp, "build"), fut_ts)
    _, _, rbj = _run_metafs_timed(bin_path, home, repo, ["rollback", "ws-fut", "--to", "base", "--json"])
    hdr_mtime_after = os.stat(hdr).st_mtime
    build_mtimes_after = [
        os.stat(os.path.join(dp, fn)).st_mtime
        for dp, _, files in os.walk(os.path.join(wp, "build"))
        for fn in files
    ]
    build_max_mtime_after = max(build_mtimes_after) if build_mtimes_after else 0.0
    b_after = _run_cpp_build_and_probe(bin_path, home, repo, "ws-fut")
    cases["future_artifact_mtime"] = {
        "v2_build": b_v2,
        "future_artifact_ts": fut_ts,
        "build_files_pushed_future": touched_fut,
        "build_max_mtime_after_rb": build_max_mtime_after,
        "hdr_mtime_after_rb": hdr_mtime_after,
        "hdr_bumped_gt_future": hdr_mtime_after > fut_ts,
        "hdr_bumped_gt_build_after_rb": hdr_mtime_after > build_max_mtime_after,
        "rollback_data": rbj.get("data") if rbj else None,
        "rollback_warnings": rbj.get("warnings") if rbj else None,
        "post_rollback_build": b_after,
        "passed": (b_v2["rc"] == 0 and b_v2["stdout"] == "V2_FUTURE:OK" and b_after["rc"] == 0 and b_after["stdout"] == "V1_BASE:OK"),
    }
    print("  2. future_artifact_mtime: stdout=%r  gt_future=%s  gt_build_after=%s (hdr=%.1f build_max=%.1f)  pass=%s" % (
        b_after["stdout"],
        cases["future_artifact_mtime"]["hdr_bumped_gt_future"],
        cases["future_artifact_mtime"]["hdr_bumped_gt_build_after_rb"],
        hdr_mtime_after,
        build_max_mtime_after,
        cases["future_artifact_mtime"]["passed"],
    ), flush=True)

    # Case 3: deleted_header (delete include/extra.h -> build fails -> rollback restores header -> build succeeds)
    _, _, cj = _run_metafs_timed(bin_path, home, repo, ["create", "ws-delhdr", "--json"])
    wp = cj["data"]["work_path"]
    extra_hdr = os.path.join(wp, "include", "extra.h")
    b_v1 = _run_cpp_build_and_probe(bin_path, home, repo, "ws-delhdr")
    os.remove(extra_hdr)
    b_missing = _run_cpp_build_and_probe(bin_path, home, repo, "ws-delhdr")
    _, _, rbj = _run_metafs_timed(bin_path, home, repo, ["rollback", "ws-delhdr", "--to", "base", "--json"])
    restored_exists = os.path.isfile(extra_hdr)
    b_after = _run_cpp_build_and_probe(bin_path, home, repo, "ws-delhdr")
    cases["deleted_header"] = {
        "initial_build": b_v1,
        "after_delete_build_rc": b_missing["rc"],
        "after_delete_failed_as_expected": b_missing["rc"] != 0,
        "header_restored_after_rb": restored_exists,
        "rollback_data": rbj.get("data") if rbj else None,
        "post_rollback_build": b_after,
        "passed": (b_v1["rc"] == 0 and b_missing["rc"] != 0 and restored_exists and b_after["rc"] == 0 and b_after["stdout"] == "V1_BASE:OK"),
    }
    print("  3. deleted_header:       del_rc=%d  restored=%s  stdout=%r  pass=%s" % (
        b_missing["rc"], restored_exists, b_after["stdout"], cases["deleted_header"]["passed"]
    ), flush=True)

    # Case 4: interrupted_build (corrupt/truncate .o & remove exe, simulate aborted build)
    # Test default `rollback` FIRST honestly; if it fails to recover a corrupt .o, also test `--clean-build`!
    _, _, cj = _run_metafs_timed(bin_path, home, repo, ["create", "ws-int", "--json"])
    wp = cj["data"]["work_path"]
    hdr = os.path.join(wp, "include", "version.h")
    b_v1 = _run_cpp_build_and_probe(bin_path, home, repo, "ws-int")
    with open(hdr, "w") as f:
        f.write('#pragma once\n#define PROBE_VERSION "V2_PARTIAL"\n')
    objs = _find_obj_files(os.path.join(wp, "build"))
    corrupted_objs = []
    for o in objs:
        with open(o, "wb") as f:
            f.write(b"\x7fTRUNCATED_PARTIAL_OBJ")
        corrupted_objs.append(os.path.relpath(o, wp))
    exe_p = os.path.join(wp, "build", "probe")
    if os.path.exists(exe_p):
        os.remove(exe_p)
    # Simulate an interrupted build step (killed before finishing)
    _, intr_p, _ = _run_metafs_timed(
        bin_path, home, repo, ["exec", "ws-int", "--", "sh", "-c", "exit 137"], check=False
    )
    _, _, rbj_def = _run_metafs_timed(bin_path, home, repo, ["rollback", "ws-int", "--to", "base", "--json"])
    b_after_def = _run_cpp_build_and_probe(bin_path, home, repo, "ws-int")
    clean_rb_info = None
    if not (b_after_def["rc"] == 0 and b_after_def["stdout"] == "V1_BASE:OK"):
        _, _, rbj_clean = _run_metafs_timed(
            bin_path, home, repo, ["rollback", "ws-int", "--to", "base", "--clean-build", "--json"]
        )
        b_after_clean = _run_cpp_build_and_probe(bin_path, home, repo, "ws-int")
        clean_rb_info = {
            "rollback_data": rbj_clean.get("data") if rbj_clean else None,
            "post_rollback_build": b_after_clean,
            "recovered": (b_after_clean["rc"] == 0 and b_after_clean["stdout"] == "V1_BASE:OK"),
        }
    def_recovered = (b_after_def["rc"] == 0 and b_after_def["stdout"] == "V1_BASE:OK")
    cases["interrupted_build"] = {
        "initial_build": b_v1,
        "corrupted_objects": corrupted_objs,
        "interrupted_exec_rc": intr_p.returncode,
        "default_rollback_data": rbj_def.get("data") if rbj_def else None,
        "default_post_rollback_build": b_after_def,
        "default_rollback_recovered": def_recovered,
        "clean_build_fallback": clean_rb_info,
        "passed": def_recovered,
    }
    print("  4. interrupted_build:    default_rc=%d stdout=%r  pass=%s  clean_fallback=%s" % (
        b_after_def["rc"],
        b_after_def["stdout"],
        def_recovered,
        clean_rb_info["recovered"] if clean_rb_info else "not_needed",
    ), flush=True)

    cpp_cleanup = _rm_all_and_gc(bin_path, home, repo, ["ws-eq", "ws-fut", "ws-delhdr", "ws-int"])

    # Bonus compact future-artifact-mtime checks on Rust (Cargo) and Zig
    bonus: Dict[str, Any] = {}
    # Rust
    r_repo = os.path.join(exp_dir, "rust_repo")
    r_home = os.path.join(exp_dir, "rust_home")
    r_ws = os.path.join(exp_dir, "rust_ws")
    os.makedirs(r_home); os.makedirs(r_ws)
    _write_stale_rust_repo(r_repo)
    _run_metafs_timed(bin_path, r_home, r_repo, ["init", "--ws-root", r_ws, "--adapters", "rust", "--json"])
    _, _, rcj = _run_metafs_timed(bin_path, r_home, r_repo, ["create", "ws-rust", "--json"])
    rwp = rcj["data"]["work_path"]
    rmain = os.path.join(rwp, "src", "main.rs")
    with open(rmain, "w") as f:
        f.write('fn main() { println!("RUST_V2_FUTURE"); }\n')
    rb_v2 = _run_metafs_timed(
        bin_path, r_home, r_repo, ["exec", "ws-rust", "--", "sh", "-c", "cargo build --offline -q && ./target/debug/rust_stale_probe"], check=False
    )[1]
    rfut_ts = float(int(time.time()) + 120)
    _set_tree_mtime(os.path.join(rwp, "target"), rfut_ts)
    _run_metafs_timed(bin_path, r_home, r_repo, ["rollback", "ws-rust", "--to", "base", "--json"])
    rmtime = os.stat(rmain).st_mtime
    rtgt_mtimes = [
        os.stat(os.path.join(dp, fn)).st_mtime
        for dp, _, files in os.walk(os.path.join(rwp, "target"))
        for fn in files
    ]
    rtgt_max_after = max(rtgt_mtimes) if rtgt_mtimes else 0.0
    rb_after = _run_metafs_timed(
        bin_path, r_home, r_repo, ["exec", "ws-rust", "--", "sh", "-c", "cargo build --offline -q && ./target/debug/rust_stale_probe"], check=False
    )[1]
    bonus["rust_future_artifact_mtime"] = {
        "v2_stdout": rb_v2.stdout.strip(),
        "future_ts": rfut_ts,
        "target_max_mtime_after_rb": rtgt_max_after,
        "src_mtime_after_rb": rmtime,
        "src_bumped_gt_future": rmtime > rfut_ts,
        "src_bumped_gt_artifact_after_rb": rmtime > rtgt_max_after,
        "post_rollback_rc": rb_after.returncode,
        "post_rollback_stdout": rb_after.stdout.strip(),
        "passed": (rb_v2.stdout.strip() == "RUST_V2_FUTURE" and rb_after.returncode == 0 and rb_after.stdout.strip() == "RUST_V1_BASE"),
    }
    print("  bonus Rust future_mtime: stdout=%r  gt_future=%s  gt_art_after=%s  pass=%s" % (
        rb_after.stdout.strip(),
        bonus["rust_future_artifact_mtime"]["src_bumped_gt_future"],
        bonus["rust_future_artifact_mtime"]["src_bumped_gt_artifact_after_rb"],
        bonus["rust_future_artifact_mtime"]["passed"],
    ), flush=True)
    _rm_all_and_gc(bin_path, r_home, r_repo, ["ws-rust"])

    # Zig
    z_repo = os.path.join(exp_dir, "zig_repo")
    z_home = os.path.join(exp_dir, "zig_home")
    z_ws = os.path.join(exp_dir, "zig_ws")
    os.makedirs(z_home); os.makedirs(z_ws)
    _write_stale_zig_repo(z_repo)
    _run_metafs_timed(bin_path, z_home, z_repo, ["init", "--ws-root", z_ws, "--adapters", "zig", "--json"])
    _, _, zcj = _run_metafs_timed(bin_path, z_home, z_repo, ["create", "ws-zig", "--json"])
    zwp = zcj["data"]["work_path"]
    zmain = os.path.join(zwp, "src", "main.zig")
    with open(zmain, "w") as f:
        f.write('const std = @import("std");\npub fn main() void {\n    std.debug.print("ZIG_V2_FUTURE\\n", .{});\n}\n')
    zb_v2 = _run_metafs_timed(
        bin_path, z_home, z_repo, ["exec", "ws-zig", "--", "sh", "-c", "zig build && ./zig-out/bin/zig_stale_probe 2>&1"], check=False
    )[1]
    zfut_ts = float(int(time.time()) + 120)
    if os.path.isdir(os.path.join(zwp, ".zig-cache")):
        _set_tree_mtime(os.path.join(zwp, ".zig-cache"), zfut_ts)
    if os.path.isdir(os.path.join(zwp, "zig-out")):
        _set_tree_mtime(os.path.join(zwp, "zig-out"), zfut_ts)
    _run_metafs_timed(bin_path, z_home, z_repo, ["rollback", "ws-zig", "--to", "base", "--json"])
    zmtime = os.stat(zmain).st_mtime
    zb_after = _run_metafs_timed(
        bin_path, z_home, z_repo, ["exec", "ws-zig", "--", "sh", "-c", "zig build && ./zig-out/bin/zig_stale_probe 2>&1"], check=False
    )[1]
    bonus["zig_future_artifact_mtime"] = {
        "v2_stdout": zb_v2.stdout.strip(),
        "future_ts": zfut_ts,
        "src_mtime_after_rb": zmtime,
        "src_bumped_gt_future": zmtime > zfut_ts,
        "post_rollback_rc": zb_after.returncode,
        "post_rollback_stdout": zb_after.stdout.strip(),
        "passed": ("ZIG_V2_FUTURE" in zb_v2.stdout and zb_after.returncode == 0 and "ZIG_V1_BASE" in zb_after.stdout),
    }
    print("  bonus Zig future_mtime:  stdout=%r  bumped=%s  pass=%s" % (
        zb_after.stdout.strip(),
        bonus["zig_future_artifact_mtime"]["src_bumped_gt_future"],
        bonus["zig_future_artifact_mtime"]["passed"],
    ), flush=True)
    _rm_all_and_gc(bin_path, z_home, z_repo, ["ws-zig"])

    _safe_rmtree(exp_dir)
    passed_4 = sum(1 for v in cases.values() if v["passed"])
    return {
        "cpp_4_case_matrix": cases,
        "cpp_passed_count": passed_4,
        "cpp_total_count": 4,
        "cpp_all_passed": (passed_4 == 4),
        "cpp_cleanup": cpp_cleanup,
        "bonus_rust_zig_future_mtime": bonus,
    }


def exp_metacodes_cp_cR_baseline(base_dir: str, rounds: int = 3) -> Dict[str, Any]:
    print("[metacodes] Fair n=%d APFS cp -cR 8x baseline (ZERO pollution) ..." % rounds, flush=True)
    pre = m2._metacodes_snapshot()
    assert pre["head"] == EXPECTED_METACODES_HEAD, "Unexpected metacodes HEAD: %s" % pre["head"]
    assert pre["status_short"] == "", "metacodes dirty before bench: %s" % pre["status_short"]
    assert pre["refs_metafs"] == "", "metacodes has refs/metafs before bench: %s" % pre["refs_metafs"]

    mc_dev = os.stat(DOGFOOD_REPO).st_dev
    base_dev = os.stat(base_dir).st_dev
    assert mc_dev == base_dev, "metacodes (%d) and bench base (%d) not on same volume" % (mc_dev, base_dev)

    excl = {".git", ".zig-cache", ".claude", "zig-out"}
    src_rel = "packages/guard/src/sandbox_helper_root.zig"
    out: Dict[str, Any] = {
        "pre_flight": pre,
        "same_volume_st_dev": mc_dev,
        "rounds": rounds,
        "num_agents": 8,
        "excluded": sorted(excl),
        "note": "Matches exact Wave 3D naive_8x_baseline exclusion set (.git, .zig-cache, .claude, zig-out); ignored evals/runs and tests/e2e/runs are copied just like Wave 3D MetaFS r0..r2.",
    }
    round_rows: List[Dict[str, Any]] = []
    pid_lock = threading.Lock()
    try:
        for r in range(rounds):
            rd = os.path.join(base_dir, "metacodes_cp_cR_r%d" % r)
            os.makedirs(rd)
            apfs_b = m2._apfs_space()
            load_pre = m2._read_uptime()
            tp0 = time.perf_counter()
            dirs: List[str] = []
            for i in range(8):
                d = os.path.join(rd, "ws_%d" % i)
                _cp_cr_repo_excl(DOGFOOD_REPO, d, excl)
                dirs.append(d)
            prep_ms = (time.perf_counter() - tp0) * 1000.0
            apfs_a = m2._apfs_space()
            apfs_d = m2._apfs_delta(apfs_b, apfs_a)
            load_post = m2._read_uptime()

            ws0 = dirs[0]
            build_eval_exists = os.path.isfile(os.path.join(ws0, "build", "eval.zig"))
            excl_absent = all(not os.path.lexists(os.path.join(ws0, e)) for e in excl)
            evals_runs_copied = os.path.isdir(os.path.join(ws0, "evals", "runs"))
            tests_e2e_runs_copied = os.path.isdir(os.path.join(ws0, "tests", "e2e", "runs"))

            row: Dict[str, Any] = {
                "round": r,
                "prep_ms": round(prep_ms, 2),
                "create_apfs_delta": apfs_d,
                "create_apfs_bavail_mib": apfs_d["statvfs_bavail_consumed_mib"],
                "create_apfs_diskutil_mib": apfs_d["diskutil_volume_used_delta_mib"],
                "build_eval_zig_present": build_eval_exists,
                "excluded_absent": excl_absent,
                "ignored_evals_runs_copied": evals_runs_copied,
                "ignored_tests_e2e_runs_copied": tests_e2e_runs_copied,
                "load_pre": load_pre["loadavg_1m"],
                "load_post": load_post["loadavg_1m"],
            }
            print(
                "  r%d cp -cR 8x: prep=%.1fms  apfs_bavail=%.2fMiB  diskutil=%.2fMiB  build/eval.zig=%s  excl_absent=%s"
                % (
                    r,
                    prep_ms,
                    apfs_d["statvfs_bavail_consumed_mib"],
                    apfs_d["diskutil_volume_used_delta_mib"] if apfs_d["diskutil_volume_used_delta_mib"] is not None else -1,
                    build_eval_exists,
                    excl_absent,
                ),
                flush=True,
            )

            # Run 1 round (r0) of 8x parallel zig build sandbox:helper -j2 for same-suite exec reference
            if r == 0:
                gc_dir = os.path.join(base_dir, "metacodes_cp_cR_zig_global")
                os.makedirs(gc_dir)
                for i, d in enumerate(dirs):
                    with open(os.path.join(d, src_rel), "a") as f:
                        f.write("\n// cp-cR baseline agent %d\n" % i)
                active: List[int] = []
                cmds = []
                for i, d in enumerate(dirs):
                    e = dict(os.environ)
                    e["ZIG_GLOBAL_CACHE_DIR"] = gc_dir
                    e["ZIG_LOCAL_CACHE_DIR"] = os.path.join(d, ".zig-cache")
                    cmds.append(("c_%d" % i, ["zig", "build", "sandbox:helper", "-j2"], d, e))
                apfs_be = m2._apfs_space()
                with m2.ArmMonitor(None, lambda: list(active)) as mon:
                    ewall_ms, eres = m2._run_parallel_subprocs(cmds, mon, active, pid_lock)
                apfs_ae = m2._apfs_space()
                ms_s = mon.summary()
                row["exec_r0"] = {
                    "wall_ms": round(ewall_ms, 2),
                    "ok": sum(1 for x in eres if x["rc"] == 0),
                    "agent_stats": m2._agent_stats(eres),
                    "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
                    "iostat_disk0_peak_mb_s": ms_s["iostat_disk0_peak_mb_s"],
                    "exec_apfs_bavail_mib": m2._apfs_delta(apfs_be, apfs_ae)["statvfs_bavail_consumed_mib"],
                    "load_pre": ms_s["pre_uptime"]["loadavg_1m"],
                    "load_post": ms_s["post_uptime"]["loadavg_1m"],
                }
                print(
                    "  r0 cp -cR exec 8x: wall=%.1fms  ok=%d/8  rss=%.1fMiB  apfs=%.2fMiB  io_peak=%s MB/s"
                    % (
                        ewall_ms,
                        row["exec_r0"]["ok"],
                        ms_s["peak_aggregate_rss_mib"] or 0,
                        row["exec_r0"]["exec_apfs_bavail_mib"],
                        ms_s["iostat_disk0_peak_mb_s"],
                    ),
                    flush=True,
                )
                _safe_rmtree(gc_dir)

            round_rows.append(row)
            _safe_rmtree(rd)
    finally:
        post = m2._metacodes_snapshot()
        out["post_flight"] = post
        out["zero_pollution_ok"] = (
            post["head"] == pre["head"]
            and post["status_short"] == ""
            and post["refs_metafs"] == ""
            and post["top_level_entries"] == pre["top_level_entries"]
        )
        print("  metacodes post-flight: zero_pollution=%s" % out["zero_pollution_ok"], flush=True)

    preps = [r["prep_ms"] for r in round_rows]
    bavails = [r["create_apfs_bavail_mib"] for r in round_rows]
    out["round_rows"] = round_rows
    out["prep_ms_summary"] = m0.summarize_ms(preps)
    out["create_apfs_bavail_mib_summary"] = {
        "n": len(bavails),
        "min": round(min(bavails), 2),
        "median": round(statistics.median(bavails), 2),
        "p95": round(m0.percentile(bavails, 95.0), 2),
        "max": round(max(bavails), 2),
        "samples": bavails,
    }
    if not out["zero_pollution_ok"]:
        raise RuntimeError("metacodes zero-pollution assertion failed!")
    return out


def _load_reused_metacodes_cpcr(json_out: str) -> Dict[str, Any]:
    raw_obj: Optional[Dict[str, Any]] = None
    if os.path.isfile(json_out):
        try:
            with open(json_out, "r") as f:
                raw_obj = json.load(f)
        except Exception:
            raw_obj = None
    if not raw_obj or "exp_metacodes_cp_cR_baseline" not in raw_obj:
        p = m0.run_cmd(
            ["git", "-C", REPO_ROOT, "show", "fe646c131f65999ba8eaef928d08e6a88c4efe5c:bench/results_m3_scale.json"],
            check=True,
        )
        raw_obj = json.loads(p.stdout)
    reused = dict(raw_obj["exp_metacodes_cp_cR_baseline"])
    reused["reused_from_commit"] = "5e7fcb27b7b395d75002573505495261d41d2ea7"
    reused["reused_from_git_blob"] = "fe646c131f65999ba8eaef928d08e6a88c4efe5c:bench/results_m3_scale.json"
    reused["reused_note"] = "Skipped re-run via --skip-metacodes-cpcr; reused verified 5e7fcb2 APFS cp -cR baseline numbers (zero metacodes reads/writes in this run)."
    return reused


def main() -> int:
    parser = argparse.ArgumentParser(description="MetaFS M3 Scale, Anti-Stale & cp -cR Baseline Suite")
    parser.add_argument("--json-out", default=os.path.join(SCRIPT_DIR, "results_m3_scale.json"))
    parser.add_argument("--exps", default="10k,50k,stale,metacodes")
    parser.add_argument("--skip-metacodes-cpcr", action="store_true")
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
    print(
        "M3 Scale Bench | HEAD=%s | RelSafe=%.2f MiB | load=%s"
        % (
            payload["metafs_git_head"][:12],
            payload["release_safe_bin"]["size_mib"],
            payload["pre_suite_uptime"]["loadavg_1m"],
        ),
        flush=True,
    )

    try:
        if "10k" in exps:
            payload["exp_10k_create"] = exp_10k_create(rel_bin, BENCH_BASE, rounds=5)
        if "50k" in exps:
            payload["exp_50k_state"] = exp_50k_state(rel_bin, BENCH_BASE, rounds=5)
        if "stale" in exps:
            payload["exp_anti_stale_matrix"] = exp_anti_stale_matrix(rel_bin, BENCH_BASE)
        if "metacodes" in exps:
            if args.skip_metacodes_cpcr:
                print("[metacodes] Skipping re-run (--skip-metacodes-cpcr); reusing verified 5e7fcb2 baseline.", flush=True)
                payload["exp_metacodes_cp_cR_baseline"] = _load_reused_metacodes_cpcr(args.json_out)
            else:
                payload["exp_metacodes_cp_cR_baseline"] = exp_metacodes_cp_cR_baseline(BENCH_BASE, rounds=3)

        with open(args.json_out, "w") as f:
            json.dump(payload, f, indent=2)
        print("Saved M3 scale JSON results to %s" % args.json_out, flush=True)
    finally:
        if not args.keep_temp:
            _safe_rmtree(BENCH_BASE)
            print("Cleaned up temp dir: %s" % BENCH_BASE, flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
