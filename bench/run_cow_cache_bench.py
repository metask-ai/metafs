#!/usr/bin/env python3
"""Pre-M1 cross-path APFS clonefile(2) build-cache mini-benchmark.

Measures true cross-path (ws1 -> ws2, distinct absolute paths on same APFS volume)
build-cache CoW reuse for:
  1. Zig 0.16.0: APFS clonefile(ws1/.zig-cache -> ws2/.zig-cache) across Debug & ReleaseSafe.
  2. Rust (Cargo 1.95.0, CARGO_INCREMENTAL=0, no sccache): APFS clonefile(ws1/target -> ws2/target)
     with incremental/ stripped, tracking per-crate `fresh: true|false` across:
       (a) offline 11-crate workspace (proc-macro + build.rs + 9 libs + bin) + fixed-path ext_dep
       (b) real crates.io deps control (serde + serde_derive [+ serde_json]) using local cargo cache

Stdlib-only, Python 3.9.6 compatible. Reuses fixtures from bench/run_m0_bench.py.
"""

import json
import os
import shutil
import subprocess
import sys
import time
from typing import Any, Dict, List, Optional, Sequence, Tuple

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import run_m0_bench as m0  # noqa: E402


def _snapshot_o_dir(cache_dir: str) -> Dict[str, Tuple[int, int]]:
    """Map o/<hash> -> (latest_mtime_ns, total_bytes) for object reuse inspection."""
    o_dir = os.path.join(cache_dir, "o")
    snap: Dict[str, Tuple[int, int]] = {}
    if not os.path.isdir(o_dir):
        return snap
    for entry in os.scandir(o_dir):
        if entry.is_dir(follow_symlinks=False):
            max_mt = 0
            tot = 0
            for root, _, files in os.walk(entry.path):
                for fn in files:
                    st = os.stat(os.path.join(root, fn), follow_symlinks=False)
                    if st.st_mtime_ns > max_mt:
                        max_mt = st.st_mtime_ns
                    tot += st.st_size
            snap[entry.name] = (max_mt, tot)
        else:
            st = entry.stat(follow_symlinks=False)
            snap[entry.name] = (st.st_mtime_ns, st.st_size)
    return snap


def _diff_o_snaps(before: Dict[str, Tuple[int, int]], after: Dict[str, Tuple[int, int]]) -> Dict[str, Any]:
    reused = 0
    modified = 0
    added = 0
    for k, val in after.items():
        if k not in before:
            added += 1
        elif before[k] == val:
            reused += 1
        else:
            modified += 1
    return {
        "before_entries": len(before),
        "after_entries": len(after),
        "reused_unchanged": reused,
        "modified_entries": modified,
        "added_entries": added,
    }


def _statvfs_used(mount_point: str) -> int:
    os.sync()
    time.sleep(0.3)
    sv = os.statvfs(mount_point)
    return (sv.f_blocks - sv.f_bfree) * sv.f_frsize


def _strip_incremental_dirs(target_dir: str) -> Dict[str, int]:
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


def _run_cargo_fresh(
    ws_dir: str,
    target_dir: Optional[str],
    offline: bool = True,
) -> Dict[str, Any]:
    cmd = ["cargo", "build", "--message-format=json"]
    if offline:
        cmd.append("--offline")
    env = dict(os.environ)
    env["CARGO_INCREMENTAL"] = "0"
    env.pop("RUSTC_WRAPPER", None)
    if target_dir is not None:
        env["CARGO_TARGET_DIR"] = target_dir
    else:
        env.pop("CARGO_TARGET_DIR", None)

    t0 = time.perf_counter()
    proc = subprocess.Popen(
        cmd,
        cwd=ws_dir,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    artifacts: List[Dict[str, Any]] = []
    build_scripts: List[Dict[str, Any]] = []
    assert proc.stdout is not None
    for line in proc.stdout:
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        reason = obj.get("reason")
        if reason == "compiler-artifact":
            tgt = obj.get("target", {})
            pkg_id = obj.get("package_id", "")
            artifacts.append({
                "name": tgt.get("name", ""),
                "kind": tgt.get("kind", []),
                "fresh": bool(obj.get("fresh", False)),
                "is_registry": "registry+" in pkg_id,
            })
        elif reason == "build-script-executed":
            pkg_id = obj.get("package_id", "")
            build_scripts.append({
                "pkg": pkg_id.split("/")[-1],
                "is_registry": "registry+" in pkg_id,
            })
    stderr = proc.stderr.read() if proc.stderr else ""
    rc = proc.wait()
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    if rc != 0:
        return {
            "ok": False,
            "rc": rc,
            "elapsed_ms": round(elapsed_ms, 2),
            "stderr_tail": stderr[-800:],
        }

    fresh_count = sum(1 for a in artifacts if a["fresh"])
    total_count = len(artifacts)
    reg_arts = [a for a in artifacts if a["is_registry"]]
    reg_fresh = sum(1 for a in reg_arts if a["fresh"])
    return {
        "ok": True,
        "rc": 0,
        "elapsed_ms": round(elapsed_ms, 2),
        "total_artifacts": total_count,
        "fresh_artifacts": fresh_count,
        "recompiled_artifacts": total_count - fresh_count,
        "fresh_pct": round(fresh_count / total_count * 100.0, 2) if total_count else None,
        "registry_total": len(reg_arts),
        "registry_fresh": reg_fresh,
        "registry_fresh_pct": round(reg_fresh / len(reg_arts) * 100.0, 2) if reg_arts else None,
        "build_scripts_executed": len(build_scripts),
        "artifacts": artifacts,
    }


def bench_zig_cow(base_dir: str, mount_point: str) -> Dict[str, Any]:
    print("[1/2] Benchmarking Zig 0.16.0 .zig-cache APFS CoW across paths ...", flush=True)
    root = os.path.join(base_dir, "zig_cow")
    m0.remove_tree(root)
    os.makedirs(root)
    out: Dict[str, Any] = {}

    for opt_mode in ("Debug", "ReleaseSafe"):
        mode_dir = os.path.join(root, opt_mode)
        ws1 = os.path.join(mode_dir, "ws1")
        ws2_empty = os.path.join(mode_dir, "ws2_empty")
        ws2_cow = os.path.join(mode_dir, "ws2_cow")
        global_cache = os.path.join(mode_dir, "zig-global")
        os.makedirs(global_cache)

        m0._write_zig_project(ws1)
        m0.clone_dir_shortcircuit(ws1, ws2_empty, set())
        m0.clone_dir_shortcircuit(ws1, ws2_cow, set())

        def build_zig(ws: str) -> Tuple[float, Dict[str, Any]]:
            lc = os.path.join(ws, ".zig-cache")
            env = dict(os.environ)
            env["ZIG_GLOBAL_CACHE_DIR"] = global_cache
            env["ZIG_LOCAL_CACHE_DIR"] = lc
            t0 = time.perf_counter()
            m0.run_cmd(
                ["zig", "build", "-Doptimize=%s" % opt_mode, "--cache-dir", lc, "-p", os.path.join(ws, "zig-out")],
                cwd=ws,
                env=env,
            )
            dt = (time.perf_counter() - t0) * 1000.0
            _, lbytes, _ = m0.dir_logical_and_alloc_bytes(lc)
            return dt, {"local_cache_bytes": lbytes}

        # ws1 cold + same-path warm no-edit baseline + same-path 1-file edit
        ws1_cold_ms, ws1_meta = build_zig(ws1)
        ws1_lc = os.path.join(ws1, ".zig-cache")
        ws1_o_snap = _snapshot_o_dir(ws1_lc)
        ws1_warm_ms, _ = build_zig(ws1)
        ws1_warm_diff = _diff_o_snaps(ws1_o_snap, _snapshot_o_dir(ws1_lc))

        # ws2 (a): empty .zig-cache baseline
        ws2_empty_ms, _ = build_zig(ws2_empty)

        # ws2 (b): APFS clonefile(ws1/.zig-cache -> ws2_cow/.zig-cache), clean rebuild
        ws2_cow_lc = os.path.join(ws2_cow, ".zig-cache")
        used_before = _statvfs_used(mount_point)
        t_cl0 = time.perf_counter()
        m0.clonefile(ws1_lc, ws2_cow_lc, m0.CLONE_NOFOLLOW)
        clone_ms = (time.perf_counter() - t_cl0) * 1000.0
        used_after_clone = _statvfs_used(mount_point)
        ws2_cow_ms, _ = build_zig(ws2_cow)
        used_after_build = _statvfs_used(mount_point)
        ws2_cow_diff = _diff_o_snaps(ws1_o_snap, _snapshot_o_dir(ws2_cow_lc))

        # Verify output equality
        o1 = m0.run_cmd([os.path.join(ws1, "zig-out", "bin", "zig_bench_app")]).stderr.strip()
        o2 = m0.run_cmd([os.path.join(ws2_cow, "zig-out", "bin", "zig_bench_app")]).stderr.strip()

        # ws2 (c): same CoW-cloned ws2/.zig-cache after 1-file edit
        snap_before_edit = _snapshot_o_dir(ws2_cow_lc)
        with open(os.path.join(ws2_cow, "src", "mod_00.zig"), "a") as f:
            f.write("\n// cow edit\n")
        ws2_cow_edit_ms, _ = build_zig(ws2_cow)
        ws2_edit_diff = _diff_o_snaps(snap_before_edit, _snapshot_o_dir(ws2_cow_lc))

        out[opt_mode] = {
            "ws1_cold_ms": round(ws1_cold_ms, 2),
            "ws1_warm_same_path_ms": round(ws1_warm_ms, 2),
            "ws1_warm_o_diff": ws1_warm_diff,
            "ws1_local_cache_bytes": ws1_meta["local_cache_bytes"],
            "ws2_empty_cache_ms": round(ws2_empty_ms, 2),
            "clonefile_zig_cache_ms": round(clone_ms, 2),
            "clonefile_statvfs_delta_bytes": used_after_clone - used_before,
            "ws2_cow_clean_ms": round(ws2_cow_ms, 2),
            "ws2_cow_after_build_statvfs_delta_bytes": used_after_build - used_before,
            "ws2_cow_clean_o_diff": ws2_cow_diff,
            "ws2_cow_1file_edit_ms": round(ws2_cow_edit_ms, 2),
            "ws2_cow_edit_o_diff": ws2_edit_diff,
            "speedup_cow_vs_ws1_cold_x": round(ws1_cold_ms / ws2_cow_ms, 2) if ws2_cow_ms > 0 else None,
            "speedup_cow_vs_ws2_empty_x": round(ws2_empty_ms / ws2_cow_ms, 2) if ws2_cow_ms > 0 else None,
            "ratio_cow_vs_ws1_warm_same_path": round(ws2_cow_ms / ws1_warm_ms, 2) if ws1_warm_ms > 0 else None,
            "outputs_match": o1 == o2,
        }
        print(
            "  Zig %-12s ws1_cold=%7.1fms  ws1_warm=%6.1fms  ws2_empty=%7.1fms  clone=%5.2fms  ws2_cow=%7.1fms (%.2fx vs cold, %.2fx vs empty, %.2fx vs warm)  ws2_edit=%7.1fms  o_reused=%d/%d (added=%d)"
            % (
                opt_mode, ws1_cold_ms, ws1_warm_ms, ws2_empty_ms, clone_ms, ws2_cow_ms,
                out[opt_mode]["speedup_cow_vs_ws1_cold_x"] or 0,
                out[opt_mode]["speedup_cow_vs_ws2_empty_x"] or 0,
                out[opt_mode]["ratio_cow_vs_ws1_warm_same_path"] or 0,
                ws2_cow_edit_ms,
                ws2_cow_diff["reused_unchanged"], ws2_cow_diff["before_entries"], ws2_cow_diff["added_entries"],
            ),
            flush=True,
        )

    m0.remove_tree(root)
    return out


def _write_offline_rust_with_ext(ws_dir: str, ext_crate: str) -> None:
    m0._write_rust_workspace(ws_dir, num_lib_crates=9)
    with open(os.path.join(ws_dir, "bench_app", "Cargo.toml"), "a") as f:
        f.write('ext_dep = { path = "%s" }\n' % ext_crate)
    mp = os.path.join(ws_dir, "bench_app", "src", "main.rs")
    with open(mp, "r") as f:
        txt = f.read()
    with open(mp, "w") as f:
        f.write(txt.replace("println!", "acc ^= ext_dep::ext_add(acc, 9);\n    println!"))


def _write_real_deps_rust_ws(ws_dir: str, include_serde_json: bool) -> None:
    os.makedirs(os.path.join(ws_dir, "src"), exist_ok=True)
    deps = ['serde = { version = "=1.0.229", features = ["derive"] }']
    if include_serde_json:
        deps.append('serde_json = "=1.0.151"')
    with open(os.path.join(ws_dir, "Cargo.toml"), "w") as f:
        f.write(
            '[package]\nname = "real_dep_bench"\nversion = "0.1.0"\nedition = "2021"\n\n'
            "[dependencies]\n%s\n" % "\n".join(deps)
        )
    if include_serde_json:
        main_rs = """use serde::{Deserialize, Serialize};

#[derive(Debug, Serialize, Deserialize)]
struct Record {
    id: u64,
    name: String,
    values: Vec<i32>,
}

fn main() {
    let r = Record { id: 7, name: "metafs".into(), values: vec![1, 2, 3] };
    let s = serde_json::to_string(&r).unwrap();
    let r2: Record = serde_json::from_str(&s).unwrap();
    println!("real_dep={} {}", r2.id, s);
}
"""
    else:
        main_rs = """use serde::{Deserialize, Serialize};

#[derive(Debug, Serialize, Deserialize)]
struct Record {
    id: u64,
    name: String,
}

fn main() {
    let r = Record { id: 7, name: "metafs".into() };
    let _ = (&r.id, &r.name);
    println!("real_dep={}", r.id);
}
"""
    with open(os.path.join(ws_dir, "src", "main.rs"), "w") as f:
        f.write(main_rs)


def _run_rust_cow_case(
    label: str,
    ws1: str,
    ws2: str,
    ws2_ext_target: str,
    edit_rel_path: str,
    bottom_edit_rel_path: Optional[str],
    mount_point: str,
) -> Dict[str, Any]:
    t1 = os.path.join(ws1, "target")
    t2 = os.path.join(ws2, "target")
    ws1_cold = _run_cargo_fresh(ws1, t1, offline=True)
    if not ws1_cold["ok"]:
        return {"skipped": True, "reason": "ws1 offline build failed", "detail": ws1_cold}

    ws1_warm = _run_cargo_fresh(ws1, t1, offline=True)
    stripped = _strip_incremental_dirs(t1)
    _, t1_logical, _ = m0.dir_logical_and_alloc_bytes(t1)
    t1_du = m0.dir_du_kb(t1) * 1024

    # Copy Cargo.lock if generated so offline ws2 resolves identically
    lock1 = os.path.join(ws1, "Cargo.lock")
    if os.path.exists(lock1):
        shutil.copy2(lock1, os.path.join(ws2, "Cargo.lock"))

    # Clone ws1/target -> ws2/target (in-work-tree target/)
    m0.remove_tree(t2)
    used_before = _statvfs_used(mount_point)
    t_cl0 = time.perf_counter()
    m0.clonefile(t1, t2, m0.CLONE_NOFOLLOW)
    clone_ms = (time.perf_counter() - t_cl0) * 1000.0
    used_after_clone = _statvfs_used(mount_point)

    ws2_cow_clean = _run_cargo_fresh(ws2, t2, offline=True)
    used_after_clean = _statvfs_used(mount_point)

    # Top-crate 1-file edit in ws2
    ep = os.path.join(ws2, edit_rel_path)
    orig_top = open(ep, "r").read()
    with open(ep, "a") as f:
        f.write("\n// cow top edit\n")
    ws2_cow_top_edit = _run_cargo_fresh(ws2, t2, offline=True)
    with open(ep, "w") as f:
        f.write(orig_top)

    # Optional bottom-layer edit on a fresh CoW target
    ws2_cow_bottom_edit = None
    if bottom_edit_rel_path:
        m0.remove_tree(t2)
        m0.clonefile(t1, t2, m0.CLONE_NOFOLLOW)
        bp = os.path.join(ws2, bottom_edit_rel_path)
        orig_b = open(bp, "r").read()
        with open(bp, "a") as f:
            f.write("\n// cow bottom edit\n")
        ws2_cow_bottom_edit = _run_cargo_fresh(ws2, t2, offline=True)
        with open(bp, "w") as f:
            f.write(orig_b)

    # External ephemeral target_dir test (ephemeral/ws2/target)
    m0.remove_tree(ws2_ext_target)
    os.makedirs(os.path.dirname(ws2_ext_target), exist_ok=True)
    m0.clonefile(t1, ws2_ext_target, m0.CLONE_NOFOLLOW)
    ws2_cow_ext_target = _run_cargo_fresh(ws2, ws2_ext_target, offline=True)
    m0.remove_tree(ws2_ext_target)

    # Clean empty target baseline for ws2 (for honest speedup comparison)
    m0.remove_tree(t2)
    ws2_empty = _run_cargo_fresh(ws2, t2, offline=True)
    m0.remove_tree(t2)

    print(
        "  Rust %-20s cold=%7.1fms  warm1=%6.1fms  clone=%5.2fms  ws2_cow=%7.1fms (fresh=%d/%d=%s%%, reg=%s%%)  top_edit=%7.1fms (fresh=%d/%d)  ext_tgt_fresh=%d/%d"
        % (
            label,
            ws1_cold["elapsed_ms"],
            ws1_warm["elapsed_ms"],
            clone_ms,
            ws2_cow_clean["elapsed_ms"],
            ws2_cow_clean["fresh_artifacts"],
            ws2_cow_clean["total_artifacts"],
            ws2_cow_clean["fresh_pct"],
            ws2_cow_clean["registry_fresh_pct"],
            ws2_cow_top_edit["elapsed_ms"],
            ws2_cow_top_edit["fresh_artifacts"],
            ws2_cow_top_edit["total_artifacts"],
            ws2_cow_ext_target["fresh_artifacts"],
            ws2_cow_ext_target["total_artifacts"],
        ),
        flush=True,
    )

    return {
        "skipped": False,
        "target_logical_bytes": t1_logical,
        "target_du_bytes": t1_du,
        "incremental_stripped": stripped,
        "clonefile_target_ms": round(clone_ms, 2),
        "clonefile_statvfs_delta_bytes": used_after_clone - used_before,
        "after_ws2_clean_statvfs_delta_bytes": used_after_clean - used_before,
        "ws1_cold": ws1_cold,
        "ws1_warm_same_path": ws1_warm,
        "ws2_empty_cold": ws2_empty,
        "ws2_cow_inws_clean": ws2_cow_clean,
        "ws2_cow_inws_top_edit": ws2_cow_top_edit,
        "ws2_cow_inws_bottom_edit": ws2_cow_bottom_edit,
        "ws2_cow_external_target_clean": ws2_cow_ext_target,
        "speedup_cow_vs_ws1_cold_x": round(ws1_cold["elapsed_ms"] / ws2_cow_clean["elapsed_ms"], 2) if ws2_cow_clean["elapsed_ms"] > 0 else None,
        "speedup_cow_vs_ws2_empty_x": round(ws2_empty["elapsed_ms"] / ws2_cow_clean["elapsed_ms"], 2) if ws2_cow_clean["elapsed_ms"] > 0 else None,
        "ratio_cow_vs_ws1_warm_same_path": round(ws2_cow_clean["elapsed_ms"] / ws1_warm["elapsed_ms"], 2) if ws1_warm["elapsed_ms"] > 0 else None,
    }


def bench_rust_cow(base_dir: str, mount_point: str) -> Dict[str, Any]:
    print("[2/2] Benchmarking Rust warm_target_cow (APFS clonefile, CARGO_INCREMENTAL=0, no sccache) ...", flush=True)
    root = os.path.join(base_dir, "rust_cow")
    m0.remove_tree(root)
    os.makedirs(root)
    res: Dict[str, Any] = {}

    # 2a: Offline 11-crate workspace + fixed-path ext_dep
    ext_root = os.path.join(root, "ext_dep")
    os.makedirs(os.path.join(ext_root, "src"))
    with open(os.path.join(ext_root, "Cargo.toml"), "w") as f:
        f.write('[package]\nname = "ext_dep"\nversion = "0.1.0"\nedition = "2021"\n')
    with open(os.path.join(ext_root, "src", "lib.rs"), "w") as f:
        f.write("pub fn ext_add(a: u64, b: u64) -> u64 { a.wrapping_add(b) }\n")

    off1 = os.path.join(root, "offline_ws1")
    off2 = os.path.join(root, "offline_ws2")
    _write_offline_rust_with_ext(off1, ext_root)
    m0.clone_dir_shortcircuit(off1, off2, set())
    res["offline_12crate_plus_ext"] = _run_rust_cow_case(
        "offline_12+ext",
        off1,
        off2,
        os.path.join(root, "ephemeral", "offline_ws2", "target"),
        os.path.join("bench_app", "src", "main.rs"),
        os.path.join("lib_core", "src", "lib.rs"),
        mount_point,
    )

    # 2b: Real crates.io deps control using local ~/.cargo/registry/cache (offline!)
    real_res: Dict[str, Any] = {"skipped": True, "reason": "no offline serde variant resolved"}
    for use_json in (True, False):
        tag = "serde_json" if use_json else "serde_derive_only"
        r1 = os.path.join(root, "real_%s_ws1" % tag)
        r2 = os.path.join(root, "real_%s_ws2" % tag)
        _write_real_deps_rust_ws(r1, include_serde_json=use_json)
        m0.clone_dir_shortcircuit(r1, r2, set())
        attempt = _run_rust_cow_case(
            "real_" + tag,
            r1,
            r2,
            os.path.join(root, "ephemeral", "real_%s_ws2" % tag, "target"),
            os.path.join("src", "main.rs"),
            None,
            mount_point,
        )
        if not attempt.get("skipped"):
            attempt["variant"] = tag
            real_res = attempt
            break
        real_res = attempt
        real_res["variant_attempted"] = tag
    res["real_crates_io_control"] = real_res

    m0.remove_tree(root)
    return res


def main() -> int:
    repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
    base_dir = os.path.realpath("/tmp/metafs-cow-bench")
    repo_dev = os.stat(repo_root).st_dev
    if os.stat("/tmp").st_dev != repo_dev:
        base_dir = os.path.realpath(os.path.join(os.path.expanduser("~"), ".cache", "metafs-cow-bench"))

    m0.remove_tree(base_dir)
    os.makedirs(base_dir, exist_ok=True)
    json_out = os.path.join(SCRIPT_DIR, "results_cow_cache.json")

    try:
        env_info = m0.collect_env_info(repo_root, base_dir)
        mount_point = env_info["mount_point"]
        payload = {
            "environment": env_info,
            "zig_cow_cache": bench_zig_cow(base_dir, mount_point),
            "rust_warm_target_cow": bench_rust_cow(base_dir, mount_point),
        }
        with open(json_out, "w") as f:
            json.dump(payload, f, indent=2)
        print("Saved CoW cache results to %s" % json_out, flush=True)
    finally:
        m0.remove_tree(base_dir)
        print("Cleaned up temp dir: %s" % base_dir, flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
