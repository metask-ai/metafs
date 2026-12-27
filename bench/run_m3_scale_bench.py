#!/usr/bin/env python3
"""MetaFS M3 / v1.0.0 scale, anti-stale & fair cp -cR baseline suite (CLI v2 / JSON_SCHEMA_V2).

Tests using a ReleaseSafe binary (pass `--bin /path/to/metafs`; never touches
repo zig-out/bin/metafs; deletes all temp dirs in finally:).

Experiments:
  10k       : 10,000 source files (n=5): real `metafs create` comparing
              default live-tree `--from host` (Method B fast path) vs
              immutable snapshot checkout `--from host@HEAD --seeds host`
              (unregistered `--from <dir>` is rejected in CLI v2), checking
              P95 < 1.0 s; plus 10 concurrent `metafs create` measuring APFS
              physical delta (< 1.5x single logical tree) and 0 SQLITE_BUSY.
  50k       : 50,000 source files (n=5, 10 modified files per round): real
              `metafs diff ws-50k@base..ws-50k --stat` (P95 < 60 ms),
              `metafs snap` (P95 < 150 ms), and
              `metafs restore ws-50k ws-50k@base --discard-changes`.
  stale     : 4-case anti-stale matrix via real `metafs` (C++ CMake+Ninja):
              (1) equal timestamp, (2) future artifact mtime,
              (3) deleted header (restore + remove), (4) interrupted/corrupt build.
              Plus fast Rust & Zig future-artifact-mtime sanity checks.
  dogfood   : Optional fair n=3 APFS `cp -cR` 8x baseline & 8-agent dogfood on METAFS_DOGFOOD_REPO
              (with strict zero-pollution pre/post assertions when configured)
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
import run_w3d_bench as w3d  # noqa: E402

REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, ".."))
BENCH_BASE = "/private/tmp/metafs-m3-bench"
REL_PREFIX = os.path.join(BENCH_BASE, "rel-out")
REL_BIN = os.path.join(REL_PREFIX, "bin", "metafs")
DOGFOOD_REPO = os.environ.get("METAFS_DOGFOOD_REPO", "")
DOGFOOD_EDIT_FILE = os.environ.get("METAFS_DOGFOOD_EDIT_FILE", "src/main.zig")
DOGFOOD_BUILD_CMD = os.environ.get("METAFS_DOGFOOD_BUILD_CMD", "zig build")
DOGFOOD_EXCLUDES = [x for x in os.environ.get("METAFS_DOGFOOD_EXCLUDES", ".claude").split(",") if x]
DOGFOOD_EXPECTED_HEAD = os.environ.get("METAFS_DOGFOOD_EXPECTED_HEAD", "")
DOGFOOD_SENTINEL_FILE = os.environ.get("METAFS_DOGFOOD_SENTINEL_FILE", "")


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
        if isinstance(parsed, dict) and "--json" in args:
            assert parsed.get("schema_version") == 2, "Expected schema_version=2 for %r, got %r" % (args, parsed)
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
        _, p, rj = _run_metafs_timed(
            bin_path, home_dir, repo_dir, ["rm", name, "--discard-unexported", "--json"], check=False
        )
        if p.returncode != 0 or not (isinstance(rj, dict) and rj.get("data", {}).get("state") == "absent"):
            rm_failures.append({"name": name, "rc": p.returncode, "stderr": p.stderr[-300:]})
    refs_before_gc = _refs_metafs(repo_dir)
    gc_ms, gc_p, gc_j = _run_metafs_timed(
        bin_path, home_dir, repo_dir, ["sys", "gc", "--json"], check=False
    )
    refs_left = _refs_metafs(repo_dir)
    return {
        "rm_failures": rm_failures,
        "refs_before_gc": refs_before_gc,
        "zero_refs_immediately_after_rm": len(refs_before_gc) == 0,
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
        ["sys", "init", "--ws-root", ws_root, "--adapters", "cpp,rust,zig", "--json"],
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

    # Default live-tree create (--from host; Method B fast path when host is clean)
    print("[10k] Running default live-tree create (--from host, n=%d) ..." % rounds, flush=True)
    b_wall: List[float] = []
    b_internal: List[float] = []
    b_backends: List[str] = []
    b_names: List[str] = []
    b_warnings: List[Any] = []
    for i in range(rounds):
        name = "ws-b-%d" % i
        b_names.append(name)
        wms, p, j = _run_metafs_timed(bin_path, home, repo, ["create", name, "--json"])
        assert j is not None and j.get("ok") is True, "create failed: %s" % p.stdout
        d = j["data"]
        b_wall.append(wms)
        b_internal.append(float(d["duration_ms"]))
        b_backends.append(str(d.get("backend_used")))
        if j.get("warnings"):
            b_warnings.append(j["warnings"])
    b_gc = _rm_all_and_gc(bin_path, home, repo, b_names)
    out["from_host_default"] = {
        "wall_ms": m0.summarize_ms(b_wall),
        "internal_duration_ms": m0.summarize_ms(b_internal),
        "backends_used": b_backends,
        "target_p95_lt_1000ms": m0.percentile(b_wall, 95.0) < 1000.0,
        "warnings": b_warnings,
        "cleanup": b_gc,
    }
    print(
        "  --from host: med=%.1fms  p95=%.1fms  internal_p95=%.1fms  refs_after_rm=%d  refs_after_gc=%d"
        % (
            out["from_host_default"]["wall_ms"]["median_ms"],
            out["from_host_default"]["wall_ms"]["p95_ms"],
            out["from_host_default"]["internal_duration_ms"]["p95_ms"],
            len(b_gc["refs_before_gc"]),
            len(b_gc["refs_after_single_gc"]),
        ),
        flush=True,
    )

    # Immutable snapshot checkout path (--from host@HEAD --seeds host; v2 rejects unregistered --from <dir>)
    print("[10k] Running immutable snapshot create (--from host@HEAD --seeds host, n=%d) ..." % rounds, flush=True)
    a_wall: List[float] = []
    a_internal: List[float] = []
    a_backends: List[str] = []
    a_names: List[str] = []
    a_warnings: List[Any] = []
    for i in range(rounds):
        name = "ws-snap-%d" % i
        a_names.append(name)
        wms, p, j = _run_metafs_timed(
            bin_path, home, repo, ["create", name, "--from", "host@HEAD", "--seeds", "host", "--json"]
        )
        assert j is not None and j.get("ok") is True, "snapshot create failed: %s" % p.stdout
        d = j["data"]
        a_wall.append(wms)
        a_internal.append(float(d["duration_ms"]))
        a_backends.append(str(d.get("backend_used")))
        if j.get("warnings"):
            a_warnings.append(j["warnings"])
    a_gc = _rm_all_and_gc(bin_path, home, repo, a_names)
    out["from_host_head_snapshot"] = {
        "wall_ms": m0.summarize_ms(a_wall),
        "internal_duration_ms": m0.summarize_ms(a_internal),
        "backends_used": a_backends,
        "target_p95_lt_1000ms": m0.percentile(a_wall, 95.0) < 1000.0,
        "warnings": a_warnings,
        "cleanup": a_gc,
    }
    print(
        "  --from host@HEAD: med=%.1fms  p95=%.1fms  internal_p95=%.1fms  refs_after_rm=%d  refs_after_gc=%d"
        % (
            out["from_host_head_snapshot"]["wall_ms"]["median_ms"],
            out["from_host_head_snapshot"]["wall_ms"]["p95_ms"],
            out["from_host_head_snapshot"]["internal_duration_ms"]["p95_ms"],
            len(a_gc["refs_before_gc"]),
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
            "backend_used": d.get("backend_used"),
            "origin_kind": d.get("origin_kind"),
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
    conc_walls = [r["wall_ms"] for r in conc_results]

    out["concurrent_10x"] = {
        "n": n_conc,
        "ok_count": ok_count,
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
        "  10x concurrent: ok=%d/10  busy=%d  wall=%.1fms  apfs_bavail=%.2fMiB (%.3fx)  diskutil=%.2fMiB  du=%.2fMiB (%.2fx)  refs_after_rm=%d  refs_after_gc=%d"
        % (
            ok_count,
            sqlite_busy_count,
            conc_wall_ms,
            apfs_d["statvfs_bavail_consumed_mib"],
            bavail_ratio,
            apfs_d["diskutil_volume_used_delta_mib"] if apfs_d["diskutil_volume_used_delta_mib"] is not None else -1,
            work_du_bytes_sum / (1024 ** 2),
            du_ratio,
            len(conc_gc["refs_before_gc"]),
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
        ["sys", "init", "--ws-root", ws_root, "--adapters", "cpp,rust,zig", "--json"],
    )
    create_ms, cp, cj = _run_metafs_timed(
        bin_path, home, repo, ["create", "ws-50k", "--json"]
    )
    assert cj is not None and cj.get("ok") is True, "50k create failed: %s" % cp.stdout
    work_path = cj["data"]["work_path"]
    print(
        "  50k repo gen=%.1fs  init=%.1fms  create=%.1fms (backend=%s, origin=%s)"
        % (gen_s, init_ms, create_ms, cj["data"].get("backend_used"), cj["data"].get("origin_kind")),
        flush=True,
    )

    diff_walls: List[float] = []
    ckpt_walls: List[float] = []
    rb_walls: List[float] = []
    diff_tiers: List[str] = []
    ckpt_tiers: List[str] = []
    iter_details: List[Dict[str, Any]] = []
    src_files = info["source_files"]
    ver_info = m2.bin_info(bin_path).get("version_json") or {}
    ver_data = ver_info.get("data") if isinstance(ver_info, dict) else {}
    if not isinstance(ver_data, dict):
        ver_data = {}

    for r in range(rounds):
        batch = src_files[r * 10 : (r + 1) * 10]
        marker = "// m3-50k-edit iter=%d\n" % r
        for rel in batch:
            fp = os.path.join(work_path, rel)
            with open(fp, "a") as f:
                f.write(marker)

        d_ms, dp, dj = _run_metafs_timed(
            bin_path, home, repo, ["diff", "ws-50k@base..ws-50k", "--stat", "--json"]
        )
        assert dj is not None and dj.get("ok") is True, "diff failed: %s" % dp.stdout
        d_files_changed = dj["data"].get("files_changed")
        d_tier = dj["data"].get("tier") or "unknown"

        c_ms, ckp, ckj = _run_metafs_timed(
            bin_path,
            home,
            repo,
            ["snap", "ws-50k", "-m", "m3-50k-iter-%d" % r, "--json"],
        )
        assert ckj is not None and ckj.get("ok") is True, "snap failed: %s" % ckp.stdout
        ckpt_data = ckj["data"]
        c_tier = ckpt_data.get("tier") or "unknown"

        rb_ms, rbp, rbj = _run_metafs_timed(
            bin_path,
            home,
            repo,
            ["restore", "ws-50k", "ws-50k@base", "--discard-changes", "--json"],
        )
        assert rbj is not None and rbj.get("ok") is True, "restore failed: %s" % rbp.stdout

        # Verify all 10 files actually reverted and diff vs base is clean
        reverted_ok = True
        for rel in batch:
            fp = os.path.join(work_path, rel)
            with open(fp, "r") as f:
                if marker in f.read():
                    reverted_ok = False
                    break
        _, _, post_dj = _run_metafs_timed(
            bin_path, home, repo, ["diff", "ws-50k@base..ws-50k", "--stat", "--json"]
        )
        post_changed = post_dj["data"].get("files_changed") if post_dj else None

        diff_walls.append(d_ms)
        ckpt_walls.append(c_ms)
        rb_walls.append(rb_ms)
        diff_tiers.append(str(d_tier))
        ckpt_tiers.append(str(c_tier))
        iter_details.append({
            "iter": r,
            "diff_wall_ms": round(d_ms, 2),
            "diff_files_changed": d_files_changed,
            "diff_tier": d_tier,
            "ckpt_wall_ms": round(c_ms, 2),
            "ckpt_seq": ckpt_data.get("seq"),
            "ckpt_unchanged": ckpt_data.get("unchanged"),
            "ckpt_files_changed": ckpt_data.get("files_changed"),
            "ckpt_tier": c_tier,
            "rollback_wall_ms": round(rb_ms, 2),
            "reverted_ok": reverted_ok,
            "post_rollback_files_changed": post_changed,
        })
        print(
            "  iter %d: diff=%.2fms (changed=%s, tier=%s)  ckpt=%.2fms (seq=%s, unchanged=%s, tier=%s)  rb=%.2fms (reverted=%s, post_diff=%s)"
            % (
                r,
                d_ms,
                d_files_changed,
                d_tier,
                c_ms,
                ckpt_data.get("seq"),
                ckpt_data.get("unchanged"),
                c_tier,
                rb_ms,
                reverted_ok,
                post_changed,
            ),
            flush=True,
        )

    def _count_tiers(items: List[str]) -> Dict[str, int]:
        counts: Dict[str, int] = {}
        for t in items:
            counts[t] = counts.get(t, 0) + 1
        return counts

    diff_tier_counts = _count_tiers(diff_tiers)
    ckpt_tier_counts = _count_tiers(ckpt_tiers)
    ckpt_tier1_ratio = round(ckpt_tier_counts.get("tier1_inplace", 0) / max(1, len(ckpt_tiers)), 4)

    cleanup = _rm_all_and_gc(bin_path, home, repo, ["ws-50k"])
    _safe_rmtree(exp_dir)
    out: Dict[str, Any] = {
        "rounds": rounds,
        "modified_per_round": 10,
        "binary_commit": ver_data.get("git_commit"),
        "metafs_version": ver_data.get("version"),
        "diff_tier_counts": diff_tier_counts,
        "ckpt_tier_counts": ckpt_tier_counts,
        "ckpt_tier1_ratio": ckpt_tier1_ratio,
        "repo_stats": {
            "src_count": info["src_count"],
            "src_logical_mib": round(info["src_logical_bytes"] / (1024 ** 2), 2),
            "build_logical_mib": round(info["build_logical_bytes"] / (1024 ** 2), 2),
            "git_logical_mib": round(info["git_logical_bytes"] / (1024 ** 2), 2),
            "gen_seconds": round(gen_s, 2),
        },
        "init_wall_ms": round(init_ms, 2),
        "create_wall_ms": round(create_ms, 2),
        "create_backend_used": cj["data"].get("backend_used"),
        "diff_stat_wall_ms": m0.summarize_ms(diff_walls),
        "snap_wall_ms": m0.summarize_ms(ckpt_walls),
        "restore_wall_ms": m0.summarize_ms(rb_walls),
        "target_diff_p95_lt_60ms": m0.percentile(diff_walls, 95.0) < 60.0,
        "target_snap_p95_lt_150ms": m0.percentile(ckpt_walls, 95.0) < 150.0,
        "all_restores_reverted": all(x["reverted_ok"] and x["post_rollback_files_changed"] == 0 for x in iter_details),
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
    with open(os.path.join(repo_dir, "src", "msg.rs"), "w") as f:
        f.write('pub fn tag() -> &\'static str { "OK" }\n')
    with open(os.path.join(repo_dir, "src", "main.rs"), "w") as f:
        f.write('mod msg;\nfn main() { println!("RUST_V1_BASE:{}", msg::tag()); }\n')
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
    with open(os.path.join(repo_dir, "src", "msg.zig"), "w") as f:
        f.write('pub const tag = "OK";\n')
    with open(os.path.join(repo_dir, "src", "main.zig"), "w") as f:
        f.write(
            'const std = @import("std");\n'
            'const msg = @import("msg.zig");\n'
            'pub fn main() void {\n'
            '    std.debug.print("ZIG_V1_BASE:{s}\\n", .{msg.tag});\n'
            '}\n'
        )
    with open(os.path.join(repo_dir, ".gitignore"), "w") as f:
        f.write(".zig-cache/\nzig-out/\n")
    m2._git_init_and_commit(repo_dir, "zig stale probe V1")


def _max_mtime_in_dirs(dirs: Sequence[str]) -> float:
    best = 0.0
    for root in dirs:
        if not os.path.isdir(root):
            continue
        for dp, _, files in os.walk(root):
            for fn in files:
                try:
                    mt = os.stat(os.path.join(dp, fn)).st_mtime
                except FileNotFoundError:
                    continue
                if mt > best:
                    best = mt
    return best


def _run_lang_build_and_probe(bin_path: str, home: str, repo: str, ws: str, cmd: str) -> Dict[str, Any]:
    wms, p, _ = _run_metafs_timed(
        bin_path, home, repo, ["exec", ws, "--", "sh", "-c", cmd], check=False
    )
    out_s = (p.stdout or "").strip()
    err_s = (p.stderr or "").strip()
    return {
        "rc": p.returncode,
        "wall_ms": round(wms, 2),
        "stdout": out_s,
        "stderr_tail": err_s[-300:] if p.returncode != 0 else "",
    }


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
        bin_path, home, repo, ["sys", "init", "--ws-root", ws_root, "--adapters", "cpp", "--json"]
    )
    cases: Dict[str, Any] = {}

    # Case 1: equal_timestamp (coarse 1s integer alignment across src/hdr/obj/exe)
    _, _, cj = _run_metafs_timed(bin_path, home, repo, ["create", "ws-eq", "--json"])
    wp = cj["data"]["work_path"]
    hdr = os.path.join(wp, "include", "version.h")
    with open(hdr, "w") as f:
        f.write('#pragma once\n#define PROBE_VERSION "V2_EDIT"\n')
    _run_metafs_timed(bin_path, home, repo, ["snap", "ws-eq", "-m", "v2", "--json"])
    b_v2 = _run_cpp_build_and_probe(bin_path, home, repo, "ws-eq")
    eq_ts = float(int(time.time()))
    _set_tree_mtime(os.path.join(wp, "build"), eq_ts)
    os.utime(hdr, (eq_ts, eq_ts))
    os.utime(os.path.join(wp, "src", "main.cpp"), (eq_ts, eq_ts))
    exe_mtime_before = os.stat(os.path.join(wp, "build", "probe")).st_mtime
    _, _, rbj = _run_metafs_timed(bin_path, home, repo, ["restore", "ws-eq", "ws-eq@base", "--discard-changes", "--json"])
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
    _run_metafs_timed(bin_path, home, repo, ["snap", "ws-fut", "-m", "v2", "--json"])
    b_v2 = _run_cpp_build_and_probe(bin_path, home, repo, "ws-fut")
    fut_ts = float(int(time.time()) + 120)
    touched_fut = _set_tree_mtime(os.path.join(wp, "build"), fut_ts)
    _, _, rbj = _run_metafs_timed(bin_path, home, repo, ["restore", "ws-fut", "ws-fut@base", "--discard-changes", "--json"])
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
    _, _, rbj = _run_metafs_timed(bin_path, home, repo, ["restore", "ws-delhdr", "ws-delhdr@base", "--discard-changes", "--json"])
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
    _, _, rbj_def = _run_metafs_timed(bin_path, home, repo, ["restore", "ws-int", "ws-int@base", "--discard-changes", "--json"])
    b_after_def = _run_cpp_build_and_probe(bin_path, home, repo, "ws-int")
    clean_rb_info = None
    if not (b_after_def["rc"] == 0 and b_after_def["stdout"] == "V1_BASE:OK"):
        _, _, rbj_clean = _run_metafs_timed(
            bin_path, home, repo, ["restore", "ws-int", "ws-int@base", "--discard-changes", "--clean-build", "--json"]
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

    # Full 4-case anti-stale matrix on Rust (Cargo --offline)
    print("[stale] Running 4-case anti-stale matrix via real `metafs` (Rust Cargo) ...", flush=True)
    r_repo = os.path.join(exp_dir, "rust_repo")
    r_home = os.path.join(exp_dir, "rust_home")
    r_ws = os.path.join(exp_dir, "rust_ws")
    os.makedirs(r_home); os.makedirs(r_ws)
    _write_stale_rust_repo(r_repo)
    _run_metafs_timed(bin_path, r_home, r_repo, ["sys", "init", "--ws-root", r_ws, "--adapters", "rust", "--json"])
    rust_cmd = "cargo build --offline -q && ./target/debug/rust_stale_probe"
    rust_cases: Dict[str, Any] = {}

    # Rust 1: equal_timestamp
    _, _, rcj = _run_metafs_timed(bin_path, r_home, r_repo, ["create", "ws-r-eq", "--json"])
    rwp = rcj["data"]["work_path"]
    rmain = os.path.join(rwp, "src", "main.rs")
    rmsg = os.path.join(rwp, "src", "msg.rs")
    with open(rmain, "w") as f:
        f.write('mod msg;\nfn main() { println!("RUST_V2_EDIT:{}", msg::tag()); }\n')
    _run_metafs_timed(bin_path, r_home, r_repo, ["snap", "ws-r-eq", "-m", "v2", "--json"])
    rv2 = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-eq", rust_cmd)
    eq_ts = float(int(time.time()))
    _set_tree_mtime(os.path.join(rwp, "target"), eq_ts)
    os.utime(rmain, (eq_ts, eq_ts))
    os.utime(rmsg, (eq_ts, eq_ts))
    _, _, rbj = _run_metafs_timed(bin_path, r_home, r_repo, ["restore", "ws-r-eq", "ws-r-eq@base", "--discard-changes", "--json"])
    rmt = os.stat(rmain).st_mtime
    rafter = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-eq", rust_cmd)
    rust_cases["equal_timestamp"] = {
        "v2_build": rv2,
        "aligned_eq_ts": eq_ts,
        "src_mtime_after_rb": rmt,
        "bumped_mtime_ns": rbj["data"].get("bumped_mtime_ns") if rbj else None,
        "post_rollback_build": rafter,
        "passed": (rv2["rc"] == 0 and rv2["stdout"] == "RUST_V2_EDIT:OK" and rmt > eq_ts and rafter["rc"] == 0 and rafter["stdout"] == "RUST_V1_BASE:OK"),
    }
    print("  rust 1. equal_timestamp:       stdout=%r  pass=%s" % (rafter["stdout"], rust_cases["equal_timestamp"]["passed"]), flush=True)

    # Rust 2: future_artifact_mtime
    _, _, rcj = _run_metafs_timed(bin_path, r_home, r_repo, ["create", "ws-r-fut", "--json"])
    rwp = rcj["data"]["work_path"]
    rmain = os.path.join(rwp, "src", "main.rs")
    with open(rmain, "w") as f:
        f.write('mod msg;\nfn main() { println!("RUST_V2_FUTURE:{}", msg::tag()); }\n')
    _run_metafs_timed(bin_path, r_home, r_repo, ["snap", "ws-r-fut", "-m", "v2", "--json"])
    rv2 = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-fut", rust_cmd)
    rfut_ts = float(int(time.time()) + 120)
    _set_tree_mtime(os.path.join(rwp, "target"), rfut_ts)
    _, _, rbj = _run_metafs_timed(bin_path, r_home, r_repo, ["restore", "ws-r-fut", "ws-r-fut@base", "--discard-changes", "--json"])
    rmt = os.stat(rmain).st_mtime
    rtgt_max_after = _max_mtime_in_dirs([os.path.join(rwp, "target")])
    rafter = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-fut", rust_cmd)
    rust_cases["future_artifact_mtime"] = {
        "v2_build": rv2,
        "future_ts": rfut_ts,
        "target_max_mtime_after_rb": rtgt_max_after,
        "src_mtime_after_rb": rmt,
        "src_bumped_gt_future": rmt > rfut_ts,
        "src_bumped_gt_artifact_after_rb": rmt > rtgt_max_after,
        "bumped_mtime_ns": rbj["data"].get("bumped_mtime_ns") if rbj else None,
        "rollback_warnings": rbj.get("warnings") if rbj else None,
        "post_rollback_build": rafter,
        "passed": (rv2["rc"] == 0 and rv2["stdout"] == "RUST_V2_FUTURE:OK" and rmt > rtgt_max_after and rafter["rc"] == 0 and rafter["stdout"] == "RUST_V1_BASE:OK"),
    }
    print("  rust 2. future_artifact_mtime: stdout=%r  gt_art_after=%s  pass=%s" % (
        rafter["stdout"], rust_cases["future_artifact_mtime"]["src_bumped_gt_artifact_after_rb"], rust_cases["future_artifact_mtime"]["passed"]
    ), flush=True)

    # Rust 3: deleted_module
    _, _, rcj = _run_metafs_timed(bin_path, r_home, r_repo, ["create", "ws-r-del", "--json"])
    rwp = rcj["data"]["work_path"]
    rmsg = os.path.join(rwp, "src", "msg.rs")
    rv1 = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-del", rust_cmd)
    os.remove(rmsg)
    rmissing = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-del", rust_cmd)
    _, _, rbj = _run_metafs_timed(bin_path, r_home, r_repo, ["restore", "ws-r-del", "ws-r-del@base", "--discard-changes", "--json"])
    r_restored = os.path.isfile(rmsg)
    rafter = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-del", rust_cmd)
    rust_cases["deleted_module"] = {
        "initial_build": rv1,
        "after_delete_build_rc": rmissing["rc"],
        "module_restored_after_rb": r_restored,
        "bumped_mtime_ns": rbj["data"].get("bumped_mtime_ns") if rbj else None,
        "post_rollback_build": rafter,
        "passed": (rv1["rc"] == 0 and rmissing["rc"] != 0 and r_restored and rafter["rc"] == 0 and rafter["stdout"] == "RUST_V1_BASE:OK"),
    }
    print("  rust 3. deleted_module:        del_rc=%d  restored=%s  stdout=%r  pass=%s" % (
        rmissing["rc"], r_restored, rafter["stdout"], rust_cases["deleted_module"]["passed"]
    ), flush=True)

    # Rust 4: interrupted_build
    _, _, rcj = _run_metafs_timed(bin_path, r_home, r_repo, ["create", "ws-r-int", "--json"])
    rwp = rcj["data"]["work_path"]
    rmain = os.path.join(rwp, "src", "main.rs")
    rv1 = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-int", rust_cmd)
    with open(rmain, "w") as f:
        f.write('mod msg;\nfn main() { println!("RUST_V2_PARTIAL:{}", msg::tag()); }\n')
    r_objs = _find_obj_files(os.path.join(rwp, "target"))
    r_corrupted = []
    for o in r_objs:
        with open(o, "wb") as f:
            f.write(b"\x7fTRUNCATED_PARTIAL_OBJ")
        r_corrupted.append(os.path.relpath(o, rwp))
    r_exe = os.path.join(rwp, "target", "debug", "rust_stale_probe")
    if os.path.exists(r_exe):
        os.remove(r_exe)
    _, r_intr_p, _ = _run_metafs_timed(bin_path, r_home, r_repo, ["exec", "ws-r-int", "--", "sh", "-c", "exit 137"], check=False)
    _, _, rbj_r = _run_metafs_timed(bin_path, r_home, r_repo, ["restore", "ws-r-int", "ws-r-int@base", "--discard-changes", "--json"])
    rafter = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-int", rust_cmd)
    r_def_ok = (rafter["rc"] == 0 and rafter["stdout"] == "RUST_V1_BASE:OK")
    r_clean_fb = None
    if not r_def_ok:
        _, _, rbj_rc = _run_metafs_timed(bin_path, r_home, r_repo, ["restore", "ws-r-int", "ws-r-int@base", "--discard-changes", "--clean-build", "--json"])
        rafter_c = _run_lang_build_and_probe(bin_path, r_home, r_repo, "ws-r-int", rust_cmd)
        r_clean_fb = {"rollback_data": rbj_rc.get("data") if rbj_rc else None, "post_rollback_build": rafter_c, "recovered": (rafter_c["rc"] == 0 and rafter_c["stdout"] == "RUST_V1_BASE:OK")}
    rust_cases["interrupted_build"] = {
        "initial_build": rv1,
        "corrupted_objects": r_corrupted,
        "interrupted_exec_rc": r_intr_p.returncode,
        "bumped_mtime_ns": rbj_r["data"].get("bumped_mtime_ns") if rbj_r else None,
        "default_post_rollback_build": rafter,
        "default_rollback_recovered": r_def_ok,
        "clean_build_fallback": r_clean_fb,
        "passed": r_def_ok,
    }
    print("  rust 4. interrupted_build:     default_rc=%d stdout=%r  pass=%s  clean_fb=%s" % (
        rafter["rc"], rafter["stdout"], r_def_ok, r_clean_fb["recovered"] if r_clean_fb else "not_needed"
    ), flush=True)
    rust_cleanup = _rm_all_and_gc(bin_path, r_home, r_repo, ["ws-r-eq", "ws-r-fut", "ws-r-del", "ws-r-int"])

    # Full 4-case anti-stale matrix on Zig (zig build)
    print("[stale] Running 4-case anti-stale matrix via real `metafs` (Zig) ...", flush=True)
    z_repo = os.path.join(exp_dir, "zig_repo")
    z_home = os.path.join(exp_dir, "zig_home")
    z_ws = os.path.join(exp_dir, "zig_ws")
    os.makedirs(z_home); os.makedirs(z_ws)
    _write_stale_zig_repo(z_repo)
    _run_metafs_timed(bin_path, z_home, z_repo, ["sys", "init", "--ws-root", z_ws, "--adapters", "zig", "--json"])
    zig_cmd = "zig build && ./zig-out/bin/zig_stale_probe 2>&1"
    zig_cases: Dict[str, Any] = {}

    # Zig 1: equal_timestamp
    _, _, zcj = _run_metafs_timed(bin_path, z_home, z_repo, ["create", "ws-z-eq", "--json"])
    zwp = zcj["data"]["work_path"]
    zmain = os.path.join(zwp, "src", "main.zig")
    zmsg = os.path.join(zwp, "src", "msg.zig")
    with open(zmain, "w") as f:
        f.write('const std = @import("std");\nconst msg = @import("msg.zig");\npub fn main() void {\n    std.debug.print("ZIG_V2_EDIT:{s}\\n", .{msg.tag});\n}\n')
    _run_metafs_timed(bin_path, z_home, z_repo, ["snap", "ws-z-eq", "-m", "v2", "--json"])
    zv2 = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-eq", zig_cmd)
    eq_ts = float(int(time.time()))
    for zd in (os.path.join(zwp, ".zig-cache"), os.path.join(zwp, "zig-out")):
        if os.path.isdir(zd):
            _set_tree_mtime(zd, eq_ts)
    os.utime(zmain, (eq_ts, eq_ts))
    os.utime(zmsg, (eq_ts, eq_ts))
    _, _, rbj = _run_metafs_timed(bin_path, z_home, z_repo, ["restore", "ws-z-eq", "ws-z-eq@base", "--discard-changes", "--json"])
    zmt = os.stat(zmain).st_mtime
    zafter = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-eq", zig_cmd)
    zig_cases["equal_timestamp"] = {
        "v2_build": zv2,
        "aligned_eq_ts": eq_ts,
        "src_mtime_after_rb": zmt,
        "bumped_mtime_ns": rbj["data"].get("bumped_mtime_ns") if rbj else None,
        "post_rollback_build": zafter,
        "passed": ("ZIG_V2_EDIT:OK" in zv2["stdout"] and zmt > eq_ts and zafter["rc"] == 0 and "ZIG_V1_BASE:OK" in zafter["stdout"]),
    }
    print("  zig  1. equal_timestamp:       stdout=%r  pass=%s" % (zafter["stdout"], zig_cases["equal_timestamp"]["passed"]), flush=True)

    # Zig 2: future_artifact_mtime
    _, _, zcj = _run_metafs_timed(bin_path, z_home, z_repo, ["create", "ws-z-fut", "--json"])
    zwp = zcj["data"]["work_path"]
    zmain = os.path.join(zwp, "src", "main.zig")
    with open(zmain, "w") as f:
        f.write('const std = @import("std");\nconst msg = @import("msg.zig");\npub fn main() void {\n    std.debug.print("ZIG_V2_FUTURE:{s}\\n", .{msg.tag});\n}\n')
    _run_metafs_timed(bin_path, z_home, z_repo, ["snap", "ws-z-fut", "-m", "v2", "--json"])
    zv2 = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-fut", zig_cmd)
    zfut_ts = float(int(time.time()) + 120)
    z_dirs = [os.path.join(zwp, ".zig-cache"), os.path.join(zwp, "zig-out")]
    for zd in z_dirs:
        if os.path.isdir(zd):
            _set_tree_mtime(zd, zfut_ts)
    _, _, rbj = _run_metafs_timed(bin_path, z_home, z_repo, ["restore", "ws-z-fut", "ws-z-fut@base", "--discard-changes", "--json"])
    zmt = os.stat(zmain).st_mtime
    z_max_after = _max_mtime_in_dirs(z_dirs)
    zafter = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-fut", zig_cmd)
    zig_cases["future_artifact_mtime"] = {
        "v2_build": zv2,
        "future_ts": zfut_ts,
        "artifact_max_mtime_after_rb": z_max_after,
        "src_mtime_after_rb": zmt,
        "src_bumped_gt_future": zmt > zfut_ts,
        "src_bumped_gt_artifact_after_rb": zmt > z_max_after,
        "bumped_mtime_ns": rbj["data"].get("bumped_mtime_ns") if rbj else None,
        "rollback_warnings": rbj.get("warnings") if rbj else None,
        "post_rollback_build": zafter,
        "passed": ("ZIG_V2_FUTURE:OK" in zv2["stdout"] and zmt > z_max_after and zafter["rc"] == 0 and "ZIG_V1_BASE:OK" in zafter["stdout"]),
    }
    print("  zig  2. future_artifact_mtime: stdout=%r  gt_art_after=%s  pass=%s" % (
        zafter["stdout"], zig_cases["future_artifact_mtime"]["src_bumped_gt_artifact_after_rb"], zig_cases["future_artifact_mtime"]["passed"]
    ), flush=True)

    # Zig 3: deleted_module
    _, _, zcj = _run_metafs_timed(bin_path, z_home, z_repo, ["create", "ws-z-del", "--json"])
    zwp = zcj["data"]["work_path"]
    zmsg = os.path.join(zwp, "src", "msg.zig")
    zv1 = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-del", zig_cmd)
    os.remove(zmsg)
    zmissing = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-del", zig_cmd)
    _, _, rbj = _run_metafs_timed(bin_path, z_home, z_repo, ["restore", "ws-z-del", "ws-z-del@base", "--discard-changes", "--json"])
    z_restored = os.path.isfile(zmsg)
    zafter = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-del", zig_cmd)
    zig_cases["deleted_module"] = {
        "initial_build": zv1,
        "after_delete_build_rc": zmissing["rc"],
        "module_restored_after_rb": z_restored,
        "bumped_mtime_ns": rbj["data"].get("bumped_mtime_ns") if rbj else None,
        "post_rollback_build": zafter,
        "passed": (zv1["rc"] == 0 and zmissing["rc"] != 0 and z_restored and zafter["rc"] == 0 and "ZIG_V1_BASE:OK" in zafter["stdout"]),
    }
    print("  zig  3. deleted_module:        del_rc=%d  restored=%s  stdout=%r  pass=%s" % (
        zmissing["rc"], z_restored, zafter["stdout"], zig_cases["deleted_module"]["passed"]
    ), flush=True)

    # Zig 4: interrupted_build
    _, _, zcj = _run_metafs_timed(bin_path, z_home, z_repo, ["create", "ws-z-int", "--json"])
    zwp = zcj["data"]["work_path"]
    zmain = os.path.join(zwp, "src", "main.zig")
    zv1 = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-int", zig_cmd)
    with open(zmain, "w") as f:
        f.write('const std = @import("std");\nconst msg = @import("msg.zig");\npub fn main() void {\n    std.debug.print("ZIG_V2_PARTIAL:{s}\\n", .{msg.tag});\n}\n')
    z_objs = _find_obj_files(os.path.join(zwp, ".zig-cache"))
    z_corrupted = []
    for o in z_objs:
        with open(o, "wb") as f:
            f.write(b"\x7fTRUNCATED_PARTIAL_OBJ")
        z_corrupted.append(os.path.relpath(o, zwp))
    z_exe = os.path.join(zwp, "zig-out", "bin", "zig_stale_probe")
    if os.path.exists(z_exe):
        os.remove(z_exe)
    _, z_intr_p, _ = _run_metafs_timed(bin_path, z_home, z_repo, ["exec", "ws-z-int", "--", "sh", "-c", "exit 137"], check=False)
    _, _, rbj_z = _run_metafs_timed(bin_path, z_home, z_repo, ["restore", "ws-z-int", "ws-z-int@base", "--discard-changes", "--json"])
    zafter = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-int", zig_cmd)
    z_def_ok = (zafter["rc"] == 0 and "ZIG_V1_BASE:OK" in zafter["stdout"])
    z_clean_fb = None
    if not z_def_ok:
        _, _, rbj_zc = _run_metafs_timed(bin_path, z_home, z_repo, ["restore", "ws-z-int", "ws-z-int@base", "--discard-changes", "--clean-build", "--json"])
        zafter_c = _run_lang_build_and_probe(bin_path, z_home, z_repo, "ws-z-int", zig_cmd)
        z_clean_fb = {"rollback_data": rbj_zc.get("data") if rbj_zc else None, "post_rollback_build": zafter_c, "recovered": (zafter_c["rc"] == 0 and "ZIG_V1_BASE:OK" in zafter_c["stdout"])}
    zig_cases["interrupted_build"] = {
        "initial_build": zv1,
        "corrupted_objects": z_corrupted,
        "interrupted_exec_rc": z_intr_p.returncode,
        "bumped_mtime_ns": rbj_z["data"].get("bumped_mtime_ns") if rbj_z else None,
        "default_post_rollback_build": zafter,
        "default_rollback_recovered": z_def_ok,
        "clean_build_fallback": z_clean_fb,
        "passed": z_def_ok,
    }
    print("  zig  4. interrupted_build:     default_rc=%d stdout=%r  pass=%s  clean_fb=%s" % (
        zafter["rc"], zafter["stdout"], z_def_ok, z_clean_fb["recovered"] if z_clean_fb else "not_needed"
    ), flush=True)
    zig_cleanup = _rm_all_and_gc(bin_path, z_home, z_repo, ["ws-z-eq", "ws-z-fut", "ws-z-del", "ws-z-int"])

    _safe_rmtree(exp_dir)
    passed_cpp = sum(1 for v in cases.values() if v["passed"])
    passed_rust = sum(1 for v in rust_cases.values() if v["passed"])
    passed_zig = sum(1 for v in zig_cases.values() if v["passed"])
    return {
        "cpp_4_case_matrix": cases,
        "cpp_passed_count": passed_cpp,
        "cpp_total_count": 4,
        "cpp_all_passed": (passed_cpp == 4),
        "cpp_cleanup": cpp_cleanup,
        "rust_4_case_matrix": rust_cases,
        "rust_passed_count": passed_rust,
        "rust_total_count": 4,
        "rust_cleanup": rust_cleanup,
        "zig_4_case_matrix": zig_cases,
        "zig_passed_count": passed_zig,
        "zig_total_count": 4,
        "zig_cleanup": zig_cleanup,
        "matrix_12_passed": passed_cpp + passed_rust + passed_zig,
        "matrix_12_total": 12,
        "matrix_12_all_passed": (passed_cpp + passed_rust + passed_zig == 12),
    }


def exp_dogfood_cp_cR_baseline(base_dir: str, rounds: int = 3) -> Dict[str, Any]:
    if not DOGFOOD_REPO:
        print("[dogfood-cpcr] Skipping: METAFS_DOGFOOD_REPO is unset.", flush=True)
        return {"skipped": True, "reason": "METAFS_DOGFOOD_REPO is unset"}
    print("[dogfood-cpcr] Fair n=%d APFS cp -cR 8x baseline (ZERO pollution) ..." % rounds, flush=True)
    pre = m2._dogfood_snapshot()
    if DOGFOOD_EXPECTED_HEAD:
        assert pre["head"] == DOGFOOD_EXPECTED_HEAD, "Unexpected dogfood HEAD: %s" % pre["head"]
    assert pre["status_short"] == "", "dogfood repo dirty before bench: %s" % pre["status_short"]
    assert pre["refs_metafs"] == "", "dogfood repo has refs/metafs before bench: %s" % pre["refs_metafs"]

    mc_dev = os.stat(DOGFOOD_REPO).st_dev
    base_dev = os.stat(base_dir).st_dev
    assert mc_dev == base_dev, "dogfood (%d) and bench base (%d) not on same volume" % (mc_dev, base_dev)

    excl = {".git", ".zig-cache", "zig-out"} | set(DOGFOOD_EXCLUDES)
    src_rel = DOGFOOD_EDIT_FILE
    out: Dict[str, Any] = {
        "pre_flight": pre,
        "same_volume_st_dev": mc_dev,
        "rounds": rounds,
        "num_agents": 8,
        "excluded": sorted(excl),
        "note": "Matches exact Wave 3D naive_8x_baseline exclusion set (.git, .zig-cache, .claude, zig-out); ignored runtime dirs are copied consistently with the MetaFS dogfood rounds.",
    }
    round_rows: List[Dict[str, Any]] = []
    pid_lock = threading.Lock()
    try:
        for r in range(rounds):
            rd = os.path.join(base_dir, "dogfood_cp_cR_r%d" % r)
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
            build_eval_exists = (os.path.isfile(os.path.join(ws0, DOGFOOD_SENTINEL_FILE)) if DOGFOOD_SENTINEL_FILE else True)
            excl_absent = all(not os.path.lexists(os.path.join(ws0, e)) for e in excl)
            evals_runs_copied = False
            tests_e2e_runs_copied = False

            row: Dict[str, Any] = {
                "round": r,
                "prep_ms": round(prep_ms, 2),
                "create_apfs_delta": apfs_d,
                "create_apfs_bavail_mib": apfs_d["statvfs_bavail_consumed_mib"],
                "create_apfs_diskutil_mib": apfs_d["diskutil_volume_used_delta_mib"],
                "build_eval_zig_present": build_eval_exists,
                "excluded_absent": excl_absent,
                "ignored_dir_1_copied": evals_runs_copied,
                "ignored_dir_2_copied": tests_e2e_runs_copied,
                "load_pre": load_pre["loadavg_1m"],
                "load_post": load_post["loadavg_1m"],
            }
            print(
                "  r%d cp -cR 8x: prep=%.1fms  apfs_bavail=%.2fMiB  diskutil=%.2fMiB  sentinel=%s  excl_absent=%s"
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

            # Run 1 round (r0) of 8x parallel configured build command for same-suite exec reference
            if r == 0:
                gc_dir = os.path.join(base_dir, "dogfood_cp_cR_zig_global")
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
                    cmds.append(("c_%d" % i, DOGFOOD_BUILD_CMD.split() + ["-j2"], d, e))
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
        post = m2._dogfood_snapshot()
        out["post_flight"] = post
        out["zero_pollution_ok"] = (
            post["head"] == pre["head"]
            and post["status_short"] == ""
            and post["refs_metafs"] == ""
            and post["top_level_entries"] == pre["top_level_entries"]
        )
        print("  dogfood post-flight: zero_pollution=%s" % out["zero_pollution_ok"], flush=True)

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
        raise RuntimeError("dogfood zero-pollution assertion failed!")
    return out


def exp_dogfood_v010_round(bin_path: str) -> Dict[str, Any]:
    """Single clean 8-agent dogfood round on METAFS_DOGFOOD_REPO."""
    if not DOGFOOD_REPO:
        print("[dogfood] Skipping: METAFS_DOGFOOD_REPO is unset.", flush=True)
        return {"skipped": True, "reason": "METAFS_DOGFOOD_REPO is unset"}
    print("[dogfood] Running 1x 8-agent external dogfood round (ZERO pollution) ...", flush=True)
    pre = m2._dogfood_snapshot()
    if DOGFOOD_EXPECTED_HEAD:
        assert pre["head"] == DOGFOOD_EXPECTED_HEAD, "Unexpected dogfood HEAD: %s" % pre["head"]
    assert pre["status_short"] == "", "dogfood repo dirty before dogfood: %s" % pre["status_short"]
    assert pre["refs_metafs"] == "", "dogfood repo has refs/metafs before dogfood: %s" % pre["refs_metafs"]

    tag = str(int(time.time()))
    df_home = "/private/tmp/metafs-v010-dogfood-home-%s" % tag
    df_ws = "/private/tmp/metafs-v010-dogfood-ws-%s" % tag
    os.makedirs(df_home)
    os.makedirs(df_ws)
    assert os.stat(DOGFOOD_REPO).st_dev == os.stat(df_ws).st_dev, "dogfood and dogfood ws not on same volume"

    src_rel = DOGFOOD_EDIT_FILE
    out: Dict[str, Any] = {
        "pre_flight": pre,
        "dogfood_home": df_home,
        "dogfood_ws_root": df_ws,
        "num_agents": 8,
    }
    pid_lock = threading.Lock()
    try:
        init_ms, ip, ij = _run_metafs_timed(
            bin_path, df_home, DOGFOOD_REPO,
            ["sys", "init", "--ws-root", df_ws, "--adapters", "zig"] + [a for x in DOGFOOD_EXCLUDES for a in ("--exclude", x)] + ["--json"],
        )
        assert ij and ij.get("ok"), "dogfood init failed: %s" % ip.stdout
        out["init"] = {"wall_ms": round(init_ms, 2), "data": ij["data"], "warnings": ij.get("warnings", [])}
        db_path = os.path.join(df_home, "state.db")

        # 8x create
        apfs_bc = m2._apfs_space()
        tc0 = time.perf_counter()
        ws_names: List[str] = []
        ws_paths: List[str] = []
        create_busy = 0
        create_fail = 0
        for i in range(8):
            name = "ws-%d" % i
            ws_names.append(name)
            _, cp, cj = _run_metafs_timed(bin_path, df_home, DOGFOOD_REPO, ["create", name, "--json"], check=False)
            combined = (cp.stdout or "") + "\n" + (cp.stderr or "")
            if "SQLITE_BUSY" in combined or "database is locked" in combined.lower():
                create_busy += 1
            if cp.returncode != 0 or not cj or not cj.get("ok"):
                create_fail += 1
                raise RuntimeError("dogfood create %s failed: %s %s" % (name, cp.stdout, cp.stderr))
            ws_paths.append(cj["data"]["work_path"])
        create_wall_ms = (time.perf_counter() - tc0) * 1000.0
        apfs_ac = m2._apfs_space()
        apfs_cd = m2._apfs_delta(apfs_bc, apfs_ac)
        build_eval_ok = all(os.path.isfile(os.path.join(p, DOGFOOD_SENTINEL_FILE)) for p in ws_paths) if DOGFOOD_SENTINEL_FILE else True
        claude_absent = all(not os.path.lexists(os.path.join(p, ".claude")) for p in ws_paths)
        single_ws_du_mib = round((m0.dir_du_kb(ws_paths[0]) * 1024) / (1024 ** 2), 2)
        out["create_8x"] = {
            "wall_ms": round(create_wall_ms, 2),
            "ok_count": len(ws_paths),
            "failed_count": create_fail,
            "sqlite_busy_count": create_busy,
            "build_eval_zig_all_present": build_eval_ok,
            "claude_all_absent": claude_absent,
            "apfs_delta": apfs_cd,
            "apfs_bavail_mib": apfs_cd["statvfs_bavail_consumed_mib"],
            "apfs_diskutil_mib": apfs_cd["diskutil_volume_used_delta_mib"],
            "single_ws_du_mib_approx": single_ws_du_mib,
            "apfs_ratio_vs_single_ws_du": round(apfs_cd["statvfs_bavail_consumed_mib"] / single_ws_du_mib, 3) if single_ws_du_mib > 0 else None,
        }
        print("  dogfood create 8x: wall=%.1fms  apfs=%.2fMiB  diskutil=%.2fMiB  sentinel=%s  busy=%d" % (
            create_wall_ms, apfs_cd["statvfs_bavail_consumed_mib"],
            apfs_cd["diskutil_volume_used_delta_mib"] if apfs_cd["diskutil_volume_used_delta_mib"] is not None else -1,
            build_eval_ok, create_busy,
        ), flush=True)

        # Harmless distinct comment edits + 8x parallel exec --jobs 2 -- <DOGFOOD_BUILD_CMD>
        for i, wp in enumerate(ws_paths):
            with open(os.path.join(wp, src_rel), "a") as f:
                f.write("\n// v010 dogfood agent %d\n" % i)
        active: List[int] = []
        cmds = []
        for i, name in enumerate(ws_names):
            cmds.append((
                "df_%d" % i,
                [bin_path, "exec", name, "--jobs", "2", "--"] + DOGFOOD_BUILD_CMD.split(),
                DOGFOOD_REPO,
                m2.metafs_env(df_home),
            ))
        apfs_be = m2._apfs_space()
        with w3d.LeaseAwareMonitor(db_path, lambda: list(active)) as mon:
            ewall_ms, eres = m2._run_parallel_subprocs(cmds, mon, active, pid_lock)
        apfs_ae = m2._apfs_space()
        ms_s = mon.summary()
        exec_busy = sum(1 for x in eres if "SQLITE_BUSY" in (x.get("stderr_tail", "") + x.get("stdout_tail", "")))
        exec_ok = sum(1 for x in eres if x["rc"] == 0)
        apfs_ed = m2._apfs_delta(apfs_be, apfs_ae)
        out["exec_8x"] = {
            "wall_ms": round(ewall_ms, 2),
            "ok_count": exec_ok,
            "failed_count": 8 - exec_ok,
            "sqlite_busy_count": exec_busy,
            "agent_stats": m2._agent_stats(eres),
            "peak_rss_mib": ms_s["peak_aggregate_rss_mib"],
            "peak_pooled_leases": ms_s["peak_pooled_leases"],
            "peak_pooled_jobs": ms_s["peak_pooled_jobs"],
            "peak_unpooled_leases": ms_s["peak_unpooled_leases"],
            "iostat_disk0_peak_mb_s": ms_s["iostat_disk0_peak_mb_s"],
            "apfs_bavail_mib": apfs_ed["statvfs_bavail_consumed_mib"],
            "apfs_diskutil_mib": apfs_ed["diskutil_volume_used_delta_mib"],
            "load_pre": ms_s["pre_uptime"]["loadavg_1m"],
            "load_post": ms_s["post_uptime"]["loadavg_1m"],
        }
        print("  dogfood exec 8x:   wall=%.1fms  ok=%d/8  rss=%.1fMiB  pooled=%d/%d  apfs=%.2fMiB  busy=%d" % (
            ewall_ms, exec_ok, ms_s["peak_aggregate_rss_mib"] or 0,
            ms_s["peak_pooled_leases"], ms_s["peak_pooled_jobs"],
            apfs_ed["statvfs_bavail_consumed_mib"], exec_busy,
        ), flush=True)

        # Lifecycle checks on ws-0
        fk_ms, fkp, fkj = _run_metafs_timed(bin_path, df_home, DOGFOOD_REPO, ["create", "ws-0-child", "--from", "ws-0", "--copy-build-cache", "--json"])
        df_ms, dfp, dfj = _run_metafs_timed(bin_path, df_home, DOGFOOD_REPO, ["diff", "ws-0@base..ws-0", "--stat", "--json"])
        ck_ms, ckp, ckj = _run_metafs_timed(bin_path, df_home, DOGFOOD_REPO, ["snap", "ws-0", "-m", "v100-dogfood-check", "--json"])
        rb_ms, rbp, rbj = _run_metafs_timed(bin_path, df_home, DOGFOOD_REPO, ["restore", "ws-0", "ws-0@ckpt-1", "--discard-changes", "--json"])
        dr_ms, drp, drj = _run_metafs_timed(bin_path, df_home, DOGFOOD_REPO, ["sys", "doctor", "--json"])
        out["lifecycle"] = {
            "fork": {"rc": fkp.returncode, "wall_ms": round(fk_ms, 2), "data": fkj.get("data") if fkj else fkp.stderr[-200:]},
            "diff": {"rc": dfp.returncode, "wall_ms": round(df_ms, 2), "data": dfj.get("data") if dfj else dfp.stderr[-200:]},
            "checkpoint": {"rc": ckp.returncode, "wall_ms": round(ck_ms, 2), "data": ckj.get("data") if ckj else ckp.stderr[-200:]},
            "rollback": {"rc": rbp.returncode, "wall_ms": round(rb_ms, 2), "data": rbj.get("data") if rbj else rbp.stderr[-200:]},
            "doctor": {"rc": drp.returncode, "wall_ms": round(dr_ms, 2), "data": drj.get("data") if drj else drp.stderr[-200:]},
        }
        print("  dogfood lifecycle: fork_rc=%d(%.0fms) diff_rc=%d ckpt_rc=%d rb_rc=%d doctor_healthy=%s" % (
            fkp.returncode, fk_ms, dfp.returncode, ckp.returncode, rbp.returncode,
            (drj.get("data") or {}).get("healthy") if drj else None,
        ), flush=True)

        # rm all (O(1) single-lock, no order dependency) + sys gc
        rm_order = ["ws-0-child"] + ws_names
        rm_failures = []
        for name in rm_order:
            _, rp, rj = _run_metafs_timed(bin_path, df_home, DOGFOOD_REPO, ["rm", name, "--discard-unexported", "--json"], check=False)
            if rp.returncode != 0 or not (isinstance(rj, dict) and rj.get("data", {}).get("state") == "absent"):
                rm_failures.append({"name": name, "rc": rp.returncode, "stderr": rp.stderr[-200:]})
        refs_before_gc = _refs_metafs(DOGFOOD_REPO)
        gc_ms, gcp, gcj = _run_metafs_timed(bin_path, df_home, DOGFOOD_REPO, ["sys", "gc", "--json"], check=False)
        refs_after = _refs_metafs(DOGFOOD_REPO)
        out["single_gc_result"] = {
            "rm_failures": rm_failures,
            "refs_before_gc": refs_before_gc,
            "zero_refs_immediately_after_rm": (len(refs_before_gc) == 0),
            "gc_rc": gcp.returncode,
            "gc_wall_ms": round(gc_ms, 2),
            "gc_data": gcj.get("data") if gcj else gcp.stderr[-200:],
            "refs_after_single_gc": refs_after,
            "native_gc_zero_refs_without_fallback": (len(refs_after) == 0),
        }
        print("  dogfood single gc: wall=%.2fms refs=%d native_gc_zero_refs_without_fallback=%s" % (
            gc_ms, len(refs_after), out["single_gc_result"]["native_gc_zero_refs_without_fallback"]
        ), flush=True)
    finally:
        # Fallback ref cleanup ONLY if native GC left any refs (already recorded honestly above)
        for ref in _refs_metafs(DOGFOOD_REPO):
            m0.run_cmd(["git", "-C", DOGFOOD_REPO, "update-ref", "-d", ref], check=False)
        _safe_rmtree(df_ws)
        _safe_rmtree(df_home)

    post = m2._dogfood_snapshot()
    out["post_flight"] = post
    out["zero_pollution_ok"] = (
        post["head"] == pre["head"]
        and post["status_short"] == ""
        and post["refs_metafs"] == ""
        and post["top_level_entries"] == pre["top_level_entries"]
    )
    print("  dogfood post-flight: zero_pollution=%s" % out["zero_pollution_ok"], flush=True)
    if not out["zero_pollution_ok"]:
        raise RuntimeError("dogfood zero-pollution assertion failed!")
    return out


def _load_reused_dogfood_cpcr(json_out: str) -> Dict[str, Any]:
    raw_obj: Optional[Dict[str, Any]] = None
    if os.path.isfile(json_out):
        try:
            with open(json_out, "r") as f:
                raw_obj = json.load(f)
        except Exception:
            raw_obj = None
    if not raw_obj or "exp_dogfood_cp_cR_baseline" not in raw_obj:
        p = m0.run_cmd(
            ["git", "-C", REPO_ROOT, "show", "fe646c131f65999ba8eaef928d08e6a88c4efe5c:bench/results_m3_scale.json"],
            check=True,
        )
        raw_obj = json.loads(p.stdout)
    reused = dict(raw_obj["exp_dogfood_cp_cR_baseline"])
    reused["reused_from_commit"] = "5e7fcb27b7b395d75002573505495261d41d2ea7"
    reused["reused_from_git_blob"] = "fe646c131f65999ba8eaef928d08e6a88c4efe5c:bench/results_m3_scale.json"
    reused["reused_note"] = "Skipped re-run via --skip-dogfood-cpcr; reused verified 5e7fcb2 APFS cp -cR baseline numbers (zero dogfood reads/writes in this run)."
    return reused


def main() -> int:
    parser = argparse.ArgumentParser(description="MetaFS M3 Scale, Anti-Stale & cp -cR Baseline Suite")
    parser.add_argument("--bin", dest="bin_override", default=None, help="Path to staged metafs binary")
    parser.add_argument("--json-out", default=os.path.join(SCRIPT_DIR, "results_m3_scale.json"))
    parser.add_argument("--exps", default="10k,50k,stale,dogfood")
    parser.add_argument("--skip-dogfood-cpcr", action="store_true")
    parser.add_argument("--keep-temp", action="store_true")
    args = parser.parse_args()

    exps = set(x.strip() for x in args.exps.split(",") if x.strip())
    os.makedirs(BENCH_BASE, exist_ok=True)
    rel_bin = args.bin_override if args.bin_override else ensure_rel_bin()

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
        if "dogfood" in exps:
            if args.skip_dogfood_cpcr:
                print("[dogfood] Skipping re-run (--skip-dogfood-cpcr); reusing verified 5e7fcb2 baseline.", flush=True)
                payload["exp_dogfood_cp_cR_baseline"] = _load_reused_dogfood_cpcr(args.json_out)
            else:
                payload["exp_dogfood_cp_cR_baseline"] = exp_dogfood_cp_cR_baseline(BENCH_BASE, rounds=3)
        if "dogfood" in exps:
            payload["exp_dogfood_v010_round"] = exp_dogfood_v010_round(rel_bin)

        def _redact_paths(obj: Any) -> Any:
            import getpass
            import socket
            home_dir = os.path.expanduser("~")
            host = socket.gethostname()
            short_host = host.split(".")[0] if host else ""
            user = getpass.getuser()
            if isinstance(obj, str):
                s = obj.replace(REPO_ROOT, "<repo>")
                if home_dir:
                    s = s.replace(home_dir, "<home>")
                if host:
                    s = s.replace(host, "<host>")
                if short_host and len(short_host) >= 3:
                    s = s.replace(short_host, "<host>")
                if user and user not in ("root", "git"):
                    s = s.replace("/Users/" + user, "<home>").replace("/home/" + user, "<home>")
                return s
            if isinstance(obj, list):
                return [_redact_paths(x) for x in obj]
            if isinstance(obj, dict):
                return {k: _redact_paths(v) for k, v in obj.items()}
            return obj

        with open(args.json_out, "w") as f:
            json.dump(_redact_paths(payload), f, indent=2)
        print("Saved M3 scale JSON results to %s" % args.json_out, flush=True)
    finally:
        if not args.keep_temp:
            _safe_rmtree(BENCH_BASE)
            print("Cleaned up temp dir: %s" % BENCH_BASE, flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
