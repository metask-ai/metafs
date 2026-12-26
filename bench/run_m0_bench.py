#!/usr/bin/env python3
"""MetaFS M0 empirical benchmark suite (macOS APFS / Apple Silicon).

Covers DESIGN.md §9.1 & §9.2:
  1. APFS clonefile(2) (direct ctypes, CLONE_NOFOLLOW=1) vs cp -cR vs cp -R
     with early exclusion of .git/ and build/, plus physical disk delta.
  2. External Git index (GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE):
     B0 freeze, inode-mismatch A/B (core.checkStat=minimal vs default),
     and steady-state diff/checkpoint latency on 10k and 50k file repos.
  3. Cross-path compiler cache hit rate & speedup (ws1 -> ws2):
     - Zig 0.16.0 (ZIG_GLOBAL_CACHE_DIR + C compilation unit)
     - C/C++ (CMake + Ninja + clang++ + sccache; logs ccache=MISSING)
     - Rust (Cargo offline multi-crate + proc-macro + build.rs + sccache)
       including --remap-path-prefix A/B and CARGO_INCREMENTAL=1 control.

Compatible with system Python 3.9.6 (stdlib only, no pip dependencies).
"""

import argparse
import ctypes
import ctypes.util
import hashlib
import json
import os
import platform
import random
import re
import shutil
import socket
import statistics
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple


CLONE_NOFOLLOW = 0x0001
UNIT_SEP = "\x1f"


def _load_clonefile() -> Optional[Callable[[bytes, bytes, int], int]]:
    if sys.platform != "darwin":
        return None
    lib_path = "/usr/lib/libSystem.B.dylib"
    if not os.path.exists(lib_path):
        found = ctypes.util.find_library("c")
        if not found:
            return None
        lib_path = found
    lib = ctypes.CDLL(lib_path, use_errno=True)
    fn = lib.clonefile
    fn.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
    fn.restype = ctypes.c_int
    return fn


CLONEFILE_FN = _load_clonefile()


def clonefile(src: str, dst: str, flags: int = CLONE_NOFOLLOW) -> None:
    if CLONEFILE_FN is None:
        raise RuntimeError("clonefile(2) unavailable on this platform")
    rc = CLONEFILE_FN(os.fsencode(src), os.fsencode(dst), flags)
    if rc != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), src, dst)


def percentile(values: Sequence[float], p: float) -> float:
    """Linear-interpolation percentile (matching numpy default)."""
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
    return {
        "n": len(values_ms),
        "min_ms": round(min(values_ms), 3),
        "median_ms": round(statistics.median(values_ms), 3),
        "p95_ms": round(percentile(values_ms, 95.0), 3),
        "max_ms": round(max(values_ms), 3),
        "mean_ms": round(statistics.fmean(values_ms), 3),
        "samples_ms": [round(v, 3) for v in values_ms],
    }


def run_cmd(
    cmd: Sequence[str],
    cwd: Optional[str] = None,
    env: Optional[Dict[str, str]] = None,
    check: bool = True,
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
        raise RuntimeError(
            "Command failed (rc=%d): %s\nstdout:\n%s\nstderr:\n%s"
            % (proc.returncode, " ".join(cmd), proc.stdout[-2000:], proc.stderr[-2000:])
        )
    return proc


def cmd_version(cmd: Sequence[str]) -> str:
    exe = shutil.which(cmd[0])
    if not exe:
        return "MISSING"
    proc = run_cmd(cmd, check=False)
    out = (proc.stdout or proc.stderr or "").strip().splitlines()
    return out[0] if out else ("rc=%d" % proc.returncode)


def dir_du_kb(path: str) -> int:
    proc = run_cmd(["du", "-sk", path])
    return int(proc.stdout.split()[0])


def dir_logical_and_alloc_bytes(path: str) -> Tuple[int, int, int]:
    """Return (file_count, logical_bytes, st_blocks_bytes)."""
    count = 0
    logical = 0
    alloc = 0
    stack = [path]
    while stack:
        cur = stack.pop()
        with os.scandir(cur) as it:
            for entry in it:
                st = entry.stat(follow_symlinks=False)
                if entry.is_dir(follow_symlinks=False):
                    stack.append(entry.path)
                else:
                    count += 1
                    logical += st.st_size
                    alloc += st.st_blocks * 512
    return count, logical, alloc


def apfs_volume_used_bytes(mount_point: str) -> Dict[str, Any]:
    """Read both diskutil exact Volume Used Space and statvfs used bytes."""
    os.sync()
    time.sleep(1.5)
    os.sync()
    sv = os.statvfs(mount_point)
    statvfs_used = (sv.f_blocks - sv.f_bfree) * sv.f_frsize
    statvfs_avail = sv.f_bavail * sv.f_frsize
    diskutil_used = None
    container_free = None
    proc = run_cmd(["diskutil", "info", mount_point], check=False)
    if proc.returncode == 0:
        m_used = re.search(r"Volume Used Space:.*?\((\d+)\s+Bytes\)", proc.stdout)
        m_free = re.search(r"Container Free Space:.*?\((\d+)\s+Bytes\)", proc.stdout)
        if m_used:
            diskutil_used = int(m_used.group(1))
        if m_free:
            container_free = int(m_free.group(1))
    return {
        "diskutil_volume_used_bytes": diskutil_used,
        "diskutil_container_free_bytes": container_free,
        "statvfs_used_bytes": statvfs_used,
        "statvfs_avail_bytes": statvfs_avail,
        "block_size": sv.f_frsize,
    }


def free_tcp_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def remove_tree(path: str) -> None:
    if os.path.lexists(path):
        shutil.rmtree(path)


def collect_env_info(repo_root: str, base_dir: str) -> Dict[str, Any]:
    sw = " | ".join(re.sub(r"\s+", " ", ln.strip()) for ln in run_cmd(["sw_vers"], check=False).stdout.splitlines() if ln.strip())
    cpu = run_cmd(["sysctl", "-n", "machdep.cpu.brand_string"], check=False).stdout.strip()
    ncpu = int(run_cmd(["sysctl", "-n", "hw.ncpu"], check=False).stdout.strip() or "0")
    mem_bytes = int(run_cmd(["sysctl", "-n", "hw.memsize"], check=False).stdout.strip() or "0")
    repo_dev = os.stat(repo_root).st_dev
    base_dev = os.stat(base_dir).st_dev
    snaps = run_cmd(["tmutil", "listlocalsnapshots", "/"], check=False).stdout.strip().splitlines()
    local_snapshots = [s for s in snaps if s and not s.startswith("Snapshots for disk")]

    mount_info = run_cmd(["df", "-k", base_dir], check=False).stdout.strip().splitlines()
    mount_point = "/System/Volumes/Data"
    if len(mount_info) >= 2:
        mount_point = mount_info[1].split()[-1]

    diskutil_out = run_cmd(["diskutil", "info", mount_point], check=False).stdout
    fs_type = ""
    block_size = 0
    for line in diskutil_out.splitlines():
        if "File System Personality:" in line:
            fs_type = line.split(":", 1)[1].strip()
        elif "Allocation Block Size:" in line:
            m = re.search(r"(\d+)\s+Bytes", line)
            if m:
                block_size = int(m.group(1))

    tools = {
        "zig": cmd_version(["zig", "version"]),
        "cargo": cmd_version(["cargo", "--version"]),
        "rustc": cmd_version(["rustc", "--version"]),
        "sccache": cmd_version(["sccache", "--version"]),
        "ccache": cmd_version(["ccache", "--version"]),
        "cmake": cmd_version(["cmake", "--version"]),
        "ninja": cmd_version(["ninja", "--version"]),
        "clang": cmd_version(["clang", "--version"]),
        "clang++": cmd_version(["clang++", "--version"]),
        "git": cmd_version(["git", "--version"]),
        "python3": platform.python_version(),
    }

    return {
        "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "os": sw,
        "kernel": platform.platform(),
        "cpu": cpu,
        "logical_cpus": ncpu,
        "ram_bytes": mem_bytes,
        "ram_gib": round(mem_bytes / (1024 ** 3), 2),
        "repo_root": repo_root,
        "repo_st_dev": repo_dev,
        "bench_base_dir": base_dir,
        "bench_st_dev": base_dev,
        "same_volume": repo_dev == base_dev,
        "mount_point": mount_point,
        "fs_type": fs_type,
        "allocation_block_size": block_size,
        "apfs_local_snapshots_count": len(local_snapshots),
        "clonefile_available": CLONEFILE_FN is not None,
        "tools": tools,
    }


def _gen_source_text(idx: int, ext: str, target_bytes: int, rng: random.Random) -> bytes:
    header = "// Synthetic MetaFS M0 benchmark source file %d (%s)\n" % (idx, ext)
    lines = [header]
    if ext == ".rs":
        lines.append("pub fn compute_%d(x: u64) -> u64 {\n" % idx)
        lines.append("    let mut acc = x.wrapping_add(%d);\n" % (idx * 17 + 3))
    elif ext == ".zig":
        lines.append("pub fn compute_%d(x: u64) u64 {\n" % idx)
        lines.append("    var acc: u64 = x +%% @as(u64, %d);\n" % (idx * 17 + 3))
    else:
        lines.append("#include <stdint.h>\n")
        lines.append("uint64_t compute_%d(uint64_t x) {\n" % idx)
        lines.append("    uint64_t acc = x + %dULL;\n" % (idx * 17 + 3))

    step = 0
    cur_len = sum(len(s) for s in lines)
    while cur_len < target_bytes - 48:
        k = rng.randint(1, 0xFFFF)
        if ext == ".rs":
            ln = "    acc = acc.wrapping_mul(%d).rotate_left(%d); // step %d\n" % (
                k | 1,
                (step % 13) + 1,
                step,
            )
        elif ext == ".zig":
            ln = "    acc = (acc *%% %d) ^ (acc >> %d); // step %d\n" % (
                k | 1,
                (step % 11) + 1,
                step,
            )
        else:
            ln = "    acc = (acc * %dULL) ^ (acc >> %d); /* step %d */\n" % (
                k | 1,
                (step % 11) + 1,
                step,
            )
        lines.append(ln)
        cur_len += len(ln)
        step += 1

    if ext == ".rs":
        lines.append("    acc\n}\n")
    elif ext == ".zig":
        lines.append("    return acc;\n}\n")
    else:
        lines.append("    return acc;\n}\n")
    return "".join(lines).encode("utf-8")


def create_synthetic_repo(repo_dir: str, num_files: int, seed: int = 42) -> Dict[str, Any]:
    """Create nested synthetic git repo with num_files (2-8 KB) + .git/ + build/."""
    remove_tree(repo_dir)
    os.makedirs(repo_dir)
    rng = random.Random(seed + num_files)
    exts = [".rs", ".cpp", ".zig"]
    src_root = os.path.join(repo_dir, "src")
    os.makedirs(src_root)

    # 20 top-level mod dirs x 10 subdirs = up to 200 leaf directories
    n_mods = 20
    n_subs = 10 if num_files >= 1000 else 5
    for m in range(n_mods):
        for s in range(n_subs):
            os.makedirs(os.path.join(src_root, "mod_%02d" % m, "sub_%02d" % s), exist_ok=True)

    source_files: List[str] = []
    for i in range(num_files):
        m = i % n_mods
        s = (i // n_mods) % n_subs
        ext = exts[i % len(exts)]
        rel = os.path.join("src", "mod_%02d" % m, "sub_%02d" % s, "file_%05d%s" % (i, ext))
        full = os.path.join(repo_dir, rel)
        size = rng.randint(2048, 8192)
        with open(full, "wb") as f:
            f.write(_gen_source_text(i, ext, size, rng))
        source_files.append(rel)

    # Top-level config/docs + ignored local seed file
    with open(os.path.join(repo_dir, "README.md"), "w") as f:
        f.write("# Synthetic MetaFS benchmark repo (%d files)\n" % num_files)
    with open(os.path.join(repo_dir, ".gitignore"), "w") as f:
        f.write("build/\n.env.local\n")
    with open(os.path.join(repo_dir, ".env.local"), "w") as f:
        f.write("METAFS_LOCAL_SEED=true\nAPI_MODE=offline\n")

    # Synthetic build/ dir (excluded during clone) ~25 MB across 50 files
    build_dir = os.path.join(repo_dir, "build")
    os.makedirs(build_dir)
    payload_512k = os.urandom(512 * 1024)
    for j in range(50):
        with open(os.path.join(build_dir, "artifact_%02d.o" % j), "wb") as f:
            f.write(payload_512k)

    # Initialize real git repo & commit tracked files
    git_env = dict(os.environ)
    git_env["GIT_AUTHOR_NAME"] = "MetaFS Bench"
    git_env["GIT_AUTHOR_EMAIL"] = "bench@metafs.local"
    git_env["GIT_COMMITTER_NAME"] = "MetaFS Bench"
    git_env["GIT_COMMITTER_EMAIL"] = "bench@metafs.local"
    run_cmd(["git", "init", "-b", "main"], cwd=repo_dir, env=git_env)
    run_cmd(["git", "add", "."], cwd=repo_dir, env=git_env)
    run_cmd(["git", "commit", "-q", "-m", "initial synthetic repo"], cwd=repo_dir, env=git_env)
    head_sha = run_cmd(["git", "rev-parse", "HEAD"], cwd=repo_dir, env=git_env).stdout.strip()

    src_count, src_logical, src_alloc = dir_logical_and_alloc_bytes(src_root)
    build_count, build_logical, _ = dir_logical_and_alloc_bytes(build_dir)
    git_count, git_logical, _ = dir_logical_and_alloc_bytes(os.path.join(repo_dir, ".git"))

    return {
        "repo_dir": repo_dir,
        "head_sha": head_sha,
        "source_files": source_files,
        "src_count": src_count,
        "src_logical_bytes": src_logical,
        "src_alloc_bytes": src_alloc,
        "build_count": build_count,
        "build_logical_bytes": build_logical,
        "git_count": git_count,
        "git_logical_bytes": git_logical,
    }


def clone_dir_shortcircuit(src: str, dst: str, excludes: set) -> Tuple[int, int]:
    """Top-level exclusion short-circuit + directory-level APFS clonefile(2)."""
    os.mkdir(dst)
    cloned = 0
    excluded = 0
    with os.scandir(src) as it:
        for entry in it:
            if entry.name in excludes:
                excluded += 1
                continue
            clonefile(entry.path, os.path.join(dst, entry.name), CLONE_NOFOLLOW)
            cloned += 1
    return cloned, excluded


def clone_file_by_file(src: str, dst: str, excludes: set) -> Tuple[int, int]:
    """Recursive walk + per-file clonefile(2), skipping excluded dir names."""
    os.mkdir(dst)
    cloned = 0
    excluded = 0
    stack = [(src, dst)]
    while stack:
        sdir, ddir = stack.pop()
        with os.scandir(sdir) as it:
            for entry in it:
                if entry.name in excludes:
                    excluded += 1
                    continue
                target = os.path.join(ddir, entry.name)
                if entry.is_dir(follow_symlinks=False):
                    os.mkdir(target)
                    stack.append((entry.path, target))
                else:
                    clonefile(entry.path, target, CLONE_NOFOLLOW)
                    cloned += 1
    return cloned, excluded


def cp_excl(src: str, dst: str, excludes: set, use_clone_flag: bool) -> None:
    os.mkdir(dst)
    entries = [
        os.path.join(src, e.name)
        for e in os.scandir(src)
        if e.name not in excludes
    ]
    cmd = ["/bin/cp", "-cR" if use_clone_flag else "-R"] + entries + [dst]
    run_cmd(cmd)


def bench_clonefile(base_dir: str, sizes: Sequence[int]) -> Dict[str, Any]:
    print("[1/3] Benchmarking APFS clonefile(2) vs cp -cR vs cp -R ...", flush=True)
    excludes = {".git", "build"}
    results: Dict[str, Any] = {"repos": {}, "disk_delta_10k_x10": {}}
    repos_root = os.path.join(base_dir, "clone_repos")
    work_root = os.path.join(base_dir, "clone_work")
    os.makedirs(repos_root, exist_ok=True)
    os.makedirs(work_root, exist_ok=True)

    for n in sizes:
        print("  -> generating %d-file synthetic repo ..." % n, flush=True)
        repo_dir = os.path.join(repos_root, "repo_%d" % n)
        meta = create_synthetic_repo(repo_dir, n)

        if n <= 1000:
            iters_fast, iters_cp_r = 10, 10
        elif n <= 10000:
            iters_fast, iters_cp_r = 7, 5
        else:
            iters_fast, iters_cp_r = 3, 1

        entry: Dict[str, Any] = {
            "num_files": n,
            "src_logical_mb": round(meta["src_logical_bytes"] / (1024 ** 2), 2),
            "excluded_build_mb": round(meta["build_logical_bytes"] / (1024 ** 2), 2),
            "excluded_git_mb": round(meta["git_logical_bytes"] / (1024 ** 2), 2),
        }

        # Verify inode changes on clonefile
        probe_dst = os.path.join(work_root, "inode_probe")
        remove_tree(probe_dst)
        clone_dir_shortcircuit(repo_dir, probe_dst, excludes)
        sample_rel = meta["source_files"][0]
        src_ino = os.stat(os.path.join(repo_dir, sample_rel)).st_ino
        dst_ino = os.stat(os.path.join(probe_dst, sample_rel)).st_ino
        entry["sample_src_inode"] = src_ino
        entry["sample_dst_inode"] = dst_ino
        entry["inode_changed"] = src_ino != dst_ino
        entry["git_excluded"] = not os.path.exists(os.path.join(probe_dst, ".git"))
        entry["build_excluded"] = not os.path.exists(os.path.join(probe_dst, "build"))
        remove_tree(probe_dst)

        # Warmup once
        w_dst = os.path.join(work_root, "warmup")
        clone_dir_shortcircuit(repo_dir, w_dst, excludes)
        remove_tree(w_dst)

        methods = [
            ("clonefile_dir_shortcircuit", iters_fast, lambda d: clone_dir_shortcircuit(repo_dir, d, excludes)),
            ("clonefile_file_by_file", iters_fast, lambda d: clone_file_by_file(repo_dir, d, excludes)),
            ("cp_cR", iters_fast, lambda d: cp_excl(repo_dir, d, excludes, True)),
            ("cp_R", iters_cp_r, lambda d: cp_excl(repo_dir, d, excludes, False)),
        ]
        for label, count, fn in methods:
            times: List[float] = []
            for i in range(count):
                dst = os.path.join(work_root, "%s_%d_%d" % (label, n, i))
                remove_tree(dst)
                t0 = time.perf_counter()
                fn(dst)
                dt = (time.perf_counter() - t0) * 1000.0
                times.append(dt)
                remove_tree(dst)
            entry[label] = summarize_ms(times)
            print(
                "     %d files %-28s median=%7.2f ms  p95=%7.2f ms (n=%d)"
                % (n, label, entry[label]["median_ms"], entry[label]["p95_ms"], count),
                flush=True,
            )

        results["repos"][str(n)] = entry

    # Physical disk delta test: 10 parallel workspaces of the 10k-file repo
    if "10000" in results["repos"]:
        print("  -> measuring physical APFS disk delta for 10 x 10k clones vs 10 x 10k copies ...", flush=True)
        repo_10k = os.path.join(repos_root, "repo_10000")
        sv_info = run_cmd(["df", "-k", base_dir]).stdout.strip().splitlines()
        mount_point = sv_info[1].split()[-1] if len(sv_info) >= 2 else "/System/Volumes/Data"

        src_only_tmp = os.path.join(work_root, "single_logical_ref")
        clone_dir_shortcircuit(repo_10k, src_only_tmp, excludes)
        single_du_kb = dir_du_kb(src_only_tmp)
        single_files, single_logical, single_alloc = dir_logical_and_alloc_bytes(src_only_tmp)
        remove_tree(src_only_tmp)

        delta_out: Dict[str, Any] = {
            "mount_point": mount_point,
            "num_workspaces": 10,
            "single_ws_files": single_files,
            "single_ws_logical_bytes": single_logical,
            "single_ws_du_bytes": single_du_kb * 1024,
            "single_ws_st_blocks_bytes": single_alloc,
        }

        for mode in ("clonefile", "cp_R"):
            batch_dir = os.path.join(work_root, "delta_%s" % mode)
            remove_tree(batch_dir)
            os.makedirs(batch_dir)
            time.sleep(1.5)
            before = apfs_volume_used_bytes(mount_point)
            t0 = time.perf_counter()
            for i in range(10):
                dst = os.path.join(batch_dir, "ws_%02d" % i)
                if mode == "clonefile":
                    clone_dir_shortcircuit(repo_10k, dst, excludes)
                else:
                    cp_excl(repo_10k, dst, excludes, False)
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            after = apfs_volume_used_bytes(mount_point)
            du_kb = dir_du_kb(batch_dir)
            _, batch_logical, batch_alloc = dir_logical_and_alloc_bytes(batch_dir)
            remove_tree(batch_dir)

            d_diskutil = None
            if before["diskutil_volume_used_bytes"] is not None and after["diskutil_volume_used_bytes"] is not None:
                d_diskutil = after["diskutil_volume_used_bytes"] - before["diskutil_volume_used_bytes"]
            d_statvfs = after["statvfs_used_bytes"] - before["statvfs_used_bytes"]
            delta_out[mode] = {
                "batch_elapsed_ms": round(elapsed_ms, 2),
                "du_reported_bytes": du_kb * 1024,
                "st_blocks_sum_bytes": batch_alloc,
                "logical_sum_bytes": batch_logical,
                "diskutil_volume_used_delta_bytes": d_diskutil,
                "statvfs_used_delta_bytes": d_statvfs,
                "ratio_diskutil_to_single_logical": (
                    round(d_diskutil / single_logical, 3) if (d_diskutil is not None and single_logical > 0) else None
                ),
                "ratio_statvfs_to_single_logical": (
                    round(d_statvfs / single_logical, 3) if single_logical > 0 else None
                ),
                "before": before,
                "after": after,
            }
            print(
                "     10x %-10s elapsed=%7.1f ms  du=%.1f MiB  diskutil_delta=%.2f MiB  statvfs_delta=%.2f MiB"
                % (
                    mode,
                    elapsed_ms,
                    (du_kb * 1024) / (1024 ** 2),
                    (d_diskutil or 0) / (1024 ** 2),
                    d_statvfs / (1024 ** 2),
                ),
                flush=True,
            )

        results["disk_delta_10k_x10"] = delta_out

    return results


def _modify_n_files(ws_dir: str, rel_files: Sequence[str], offset: int, count: int, tag: str) -> None:
    for i in range(count):
        rel = rel_files[(offset + i) % len(rel_files)]
        p = os.path.join(ws_dir, rel)
        with open(p, "a") as f:
            f.write("// %s %d\n" % (tag, i))


def _git_ext_env(host_git_dir: str, ws_dir: str, index_path: str) -> Dict[str, str]:
    env = dict(os.environ)
    env["GIT_DIR"] = host_git_dir
    env["GIT_WORK_TREE"] = ws_dir
    env["GIT_INDEX_FILE"] = index_path
    env["GIT_AUTHOR_NAME"] = "MetaFS Bench"
    env["GIT_AUTHOR_EMAIL"] = "bench@metafs.local"
    env["GIT_COMMITTER_NAME"] = "MetaFS Bench"
    env["GIT_COMMITTER_EMAIL"] = "bench@metafs.local"
    return env


def _git_flags(check_stat: str) -> List[str]:
    return [
        "git",
        "-c", "core.checkStat=%s" % check_stat,
        "-c", "core.fileMode=true",
        "-c", "core.quotepath=false",
    ]


def _has_ancestor_git(path: str) -> bool:
    cur = os.path.abspath(path)
    while True:
        if os.path.exists(os.path.join(cur, ".git")):
            return True
        parent = os.path.dirname(cur)
        if parent == cur:
            return False
        cur = parent


def bench_external_git(base_dir: str, sizes: Sequence[int]) -> Dict[str, Any]:
    print("[2/3] Benchmarking External Git Index (GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE) ...", flush=True)
    excludes = {".git", "build"}
    repos_root = os.path.join(base_dir, "clone_repos")
    git_work_root = os.path.join(base_dir, "git_work")
    remove_tree(git_work_root)
    os.makedirs(git_work_root)
    out: Dict[str, Any] = {}

    for n in [s for s in sizes if s in (10000, 50000)]:
        repo_dir = os.path.join(repos_root, "repo_%d" % n)
        if not os.path.isdir(repo_dir):
            continue
        host_git_dir = os.path.join(repo_dir, ".git")
        host_index = os.path.join(host_git_dir, "index")
        host_head_before = run_cmd(["git", "-C", repo_dir, "rev-parse", "HEAD"]).stdout.strip()
        host_index_hash_before = hashlib.sha256(open(host_index, "rb").read()).hexdigest()
        rel_files = sorted(
            os.path.relpath(os.path.join(r, fn), repo_dir)
            for r, dirs, files in os.walk(os.path.join(repo_dir, "src"))
            for fn in files
        )

        iters_b0 = 7 if n == 10000 else 3
        iters_ops = 10 if n == 10000 else 3
        section: Dict[str, Any] = {"num_files": n}

        # 2A: B0 freeze Method A (literal DESIGN.md §5.2: read-tree + add -A + write-tree + update-ref)
        b0_a_clone_ms: List[float] = []
        b0_a_freeze_ms: List[float] = []
        b0_a_total_ms: List[float] = []
        b0_b_freeze_ms: List[float] = []
        b0_b_total_ms: List[float] = []

        for i in range(iters_b0):
            node_dir = os.path.join(git_work_root, "b0a_%d_%d" % (n, i))
            ws_dir = os.path.join(node_dir, "work")
            idx = os.path.join(node_dir, "index")
            os.makedirs(node_dir)
            t0 = time.perf_counter()
            clone_dir_shortcircuit(repo_dir, ws_dir, excludes)
            t1 = time.perf_counter()
            env = _git_ext_env(host_git_dir, ws_dir, idx)
            g = _git_flags("minimal")
            run_cmd(g + ["read-tree", host_head_before], env=env)
            run_cmd(g + ["add", "-A"], env=env)
            tree_sha = run_cmd(g + ["write-tree"], env=env).stdout.strip()
            head_tree = run_cmd(g + ["rev-parse", "%s^{tree}" % host_head_before], env=env).stdout.strip()
            b0_sha = host_head_before if tree_sha == head_tree else run_cmd(
                g + ["commit-tree", tree_sha, "-p", host_head_before, "-m", "metafs:base"], env=env
            ).stdout.strip()
            ref_name = "refs/metafs/nodes/bench_a_%d_%d/base" % (n, i)
            run_cmd(g + ["update-ref", ref_name, b0_sha], env=env)
            t2 = time.perf_counter()
            b0_a_clone_ms.append((t1 - t0) * 1000.0)
            b0_a_freeze_ms.append((t2 - t1) * 1000.0)
            b0_a_total_ms.append((t2 - t0) * 1000.0)
            run_cmd(g + ["update-ref", "-d", ref_name], env=env)
            if i == 0:
                section["ws_has_ancestor_git"] = _has_ancestor_git(ws_dir)
            remove_tree(node_dir)

        # 2B: B0 freeze Method B (copy host index + core.checkStat=minimal + add -A + write-tree + update-ref)
        for i in range(iters_b0):
            node_dir = os.path.join(git_work_root, "b0b_%d_%d" % (n, i))
            ws_dir = os.path.join(node_dir, "work")
            idx = os.path.join(node_dir, "index")
            os.makedirs(node_dir)
            t0 = time.perf_counter()
            clone_dir_shortcircuit(repo_dir, ws_dir, excludes)
            t1 = time.perf_counter()
            shutil.copy2(host_index, idx)
            env = _git_ext_env(host_git_dir, ws_dir, idx)
            g = _git_flags("minimal")
            run_cmd(g + ["add", "-A"], env=env)
            tree_sha = run_cmd(g + ["write-tree"], env=env).stdout.strip()
            head_tree = run_cmd(g + ["rev-parse", "%s^{tree}" % host_head_before], env=env).stdout.strip()
            b0_sha = host_head_before if tree_sha == head_tree else run_cmd(
                g + ["commit-tree", tree_sha, "-p", host_head_before, "-m", "metafs:base"], env=env
            ).stdout.strip()
            ref_name = "refs/metafs/nodes/bench_b_%d_%d/base" % (n, i)
            run_cmd(g + ["update-ref", ref_name, b0_sha], env=env)
            t2 = time.perf_counter()
            b0_b_freeze_ms.append((t2 - t1) * 1000.0)
            b0_b_total_ms.append((t2 - t0) * 1000.0)
            run_cmd(g + ["update-ref", "-d", ref_name], env=env)
            remove_tree(node_dir)

        section["b0_method_a_read_tree"] = {
            "clone_ms": summarize_ms(b0_a_clone_ms),
            "freeze_ms": summarize_ms(b0_a_freeze_ms),
            "total_ms": summarize_ms(b0_a_total_ms),
        }
        section["b0_method_b_copy_index_minimal"] = {
            "freeze_ms": summarize_ms(b0_b_freeze_ms),
            "total_ms": summarize_ms(b0_b_total_ms),
        }

        # 2C: Dirty-host B0 freeze (10 modified tracked files -> exercises commit-tree)
        dirty_node = os.path.join(git_work_root, "b0_dirty_%d" % n)
        dirty_ws = os.path.join(dirty_node, "work")
        dirty_idx = os.path.join(dirty_node, "index")
        os.makedirs(dirty_node)
        clone_dir_shortcircuit(repo_dir, dirty_ws, excludes)
        _modify_n_files(dirty_ws, rel_files, 0, 10, "dirty_host")
        shutil.copy2(host_index, dirty_idx)
        t0 = time.perf_counter()
        env_d = _git_ext_env(host_git_dir, dirty_ws, dirty_idx)
        g_min = _git_flags("minimal")
        run_cmd(g_min + ["add", "-A"], env=env_d)
        t_sha = run_cmd(g_min + ["write-tree"], env=env_d).stdout.strip()
        b0_dirty_sha = run_cmd(
            g_min + ["commit-tree", t_sha, "-p", host_head_before, "-m", "metafs:base:dirty"], env=env_d
        ).stdout.strip()
        dirty_ref = "refs/metafs/nodes/bench_dirty_%d/base" % n
        run_cmd(g_min + ["update-ref", dirty_ref, b0_dirty_sha], env=env_d)
        section["b0_dirty_commit_tree_ms"] = round((time.perf_counter() - t0) * 1000.0, 3)
        run_cmd(g_min + ["update-ref", "-d", dirty_ref], env=env_d)
        remove_tree(dirty_node)

        # 2D: Post-clone inode-mismatch A/B (copied host index with stale inodes!)
        mismatch_node = os.path.join(git_work_root, "mismatch_%d" % n)
        mismatch_ws = os.path.join(mismatch_node, "work")
        mismatch_idx = os.path.join(mismatch_node, "index")
        os.makedirs(mismatch_node)
        clone_dir_shortcircuit(repo_dir, mismatch_ws, excludes)
        _modify_n_files(mismatch_ws, rel_files, 0, 10, "mismatch")
        env_mm = _git_ext_env(host_git_dir, mismatch_ws, mismatch_idx)
        mismatch_res: Dict[str, Any] = {}
        for mode in ("minimal", "default"):
            diff_ms: List[float] = []
            refresh_ms: List[float] = []
            ckpt_ms: List[float] = []
            g = _git_flags(mode)
            for i in range(iters_ops):
                shutil.copy2(host_index, mismatch_idx)
                t0 = time.perf_counter()
                p_diff = run_cmd(g + ["diff", "--stat"], env=env_mm)
                diff_ms.append((time.perf_counter() - t0) * 1000.0)
                if i == 0 and "10 files changed" not in p_diff.stdout:
                    raise RuntimeError("Expected 10 files changed in mismatch diff (%s), got: %s" % (mode, p_diff.stdout))

                shutil.copy2(host_index, mismatch_idx)
                t0 = time.perf_counter()
                run_cmd(g + ["status", "--short"], env=env_mm)
                refresh_ms.append((time.perf_counter() - t0) * 1000.0)

                shutil.copy2(host_index, mismatch_idx)
                t0 = time.perf_counter()
                run_cmd(g + ["add", "-A"], env=env_mm)
                ts = run_cmd(g + ["write-tree"], env=env_mm).stdout.strip()
                cs = run_cmd(g + ["commit-tree", ts, "-p", host_head_before, "-m", "mm"], env=env_mm).stdout.strip()
                rn = "refs/metafs/nodes/mm_%s_%d_%d/ckpt" % (mode, n, i)
                run_cmd(g + ["update-ref", rn, cs], env=env_mm)
                ckpt_ms.append((time.perf_counter() - t0) * 1000.0)
                run_cmd(g + ["update-ref", "-d", rn], env=env_mm)
            mismatch_res[mode] = {
                "diff_stat_ms": summarize_ms(diff_ms),
                "status_short_ms": summarize_ms(refresh_ms),
                "checkpoint_ms": summarize_ms(ckpt_ms),
            }
        section["inode_mismatch_ab"] = mismatch_res
        remove_tree(mismatch_node)

        # 2E: Steady-state post-B0 diff & checkpoint (10 modified files per iteration)
        ss_node = os.path.join(git_work_root, "steady_%d" % n)
        ss_ws = os.path.join(ss_node, "work")
        ss_idx = os.path.join(ss_node, "index")
        os.makedirs(ss_node)
        clone_dir_shortcircuit(repo_dir, ss_ws, excludes)
        env_ss = _git_ext_env(host_git_dir, ss_ws, ss_idx)
        shutil.copy2(host_index, ss_idx)
        run_cmd(_git_flags("minimal") + ["add", "-A"], env=env_ss)
        prev_sha = host_head_before

        steady_res: Dict[str, Any] = {}
        for mode in ("minimal", "default"):
            diff_ms = []
            diff_files_ms = []
            ckpt_ms = []
            g = _git_flags(mode)
            created_refs: List[str] = []
            for i in range(iters_ops):
                _modify_n_files(ss_ws, rel_files, (i * 10) % len(rel_files), 10, "ss_%s_%d" % (mode, i))
                t0 = time.perf_counter()
                p_diff = run_cmd(g + ["diff", "--stat"], env=env_ss)
                diff_ms.append((time.perf_counter() - t0) * 1000.0)
                if i == 0 and "10 files changed" not in p_diff.stdout:
                    raise RuntimeError("Expected 10 files changed in steady diff (%s), got: %s" % (mode, p_diff.stdout))

                t0 = time.perf_counter()
                run_cmd(g + ["diff-files", "--name-only"], env=env_ss)
                diff_files_ms.append((time.perf_counter() - t0) * 1000.0)

                t0 = time.perf_counter()
                run_cmd(g + ["add", "-A"], env=env_ss)
                ts = run_cmd(g + ["write-tree"], env=env_ss).stdout.strip()
                cs = run_cmd(g + ["commit-tree", ts, "-p", prev_sha, "-m", "ckpt %d" % i], env=env_ss).stdout.strip()
                rn = "refs/metafs/nodes/ss_%s_%d/ckpt-%d" % (mode, n, i)
                run_cmd(g + ["update-ref", rn, cs], env=env_ss)
                ckpt_ms.append((time.perf_counter() - t0) * 1000.0)
                prev_sha = cs
                created_refs.append(rn)
            for rn in created_refs:
                run_cmd(g + ["update-ref", "-d", rn], env=env_ss)
            steady_res[mode] = {
                "diff_stat_ms": summarize_ms(diff_ms),
                "diff_files_ms": summarize_ms(diff_files_ms),
                "checkpoint_ms": summarize_ms(ckpt_ms),
            }
        section["steady_state_post_b0"] = steady_res
        remove_tree(ss_node)

        host_head_after = run_cmd(["git", "-C", repo_dir, "rev-parse", "HEAD"]).stdout.strip()
        host_index_hash_after = hashlib.sha256(open(host_index, "rb").read()).hexdigest()
        section["host_head_unchanged"] = host_head_before == host_head_after
        section["host_index_unchanged"] = host_index_hash_before == host_index_hash_after

        print(
            "  -> %d files: B0(A)=%.1f/%.1fms  B0(B)=%.1f/%.1fms  mismatch diff(min/def)=%.1f/%.1fms  steady diff(min)=%.1fms  ckpt(min)=%.1fms"
            % (
                n,
                section["b0_method_a_read_tree"]["total_ms"]["median_ms"],
                section["b0_method_a_read_tree"]["total_ms"]["p95_ms"],
                section["b0_method_b_copy_index_minimal"]["total_ms"]["median_ms"],
                section["b0_method_b_copy_index_minimal"]["total_ms"]["p95_ms"],
                mismatch_res["minimal"]["diff_stat_ms"]["median_ms"],
                mismatch_res["default"]["diff_stat_ms"]["median_ms"],
                steady_res["minimal"]["diff_stat_ms"]["median_ms"],
                steady_res["minimal"]["checkpoint_ms"]["median_ms"],
            ),
            flush=True,
        )
        out[str(n)] = section

    remove_tree(git_work_root)
    return out


class SccacheSession:
    """Isolated sccache daemon pinned to a dedicated SCCACHE_DIR and TCP port."""

    def __init__(self, cache_dir: str):
        self.cache_dir = cache_dir
        self.port = free_tcp_port()
        os.makedirs(cache_dir, exist_ok=True)
        self.env_patch = {
            "SCCACHE_DIR": cache_dir,
            "SCCACHE_SERVER_PORT": str(self.port),
            "SCCACHE_IDLE_TIMEOUT": "120",
        }

    def env(self, extra: Optional[Dict[str, str]] = None) -> Dict[str, str]:
        e = dict(os.environ)
        e.update(self.env_patch)
        if extra:
            e.update(extra)
        return e

    def __enter__(self) -> "SccacheSession":
        run_cmd(["sccache", "--start-server"], env=self.env(), check=True)
        run_cmd(["sccache", "--zero-stats"], env=self.env(), check=True)
        return self

    def zero_stats(self) -> None:
        run_cmd(["sccache", "--zero-stats"], env=self.env(), check=True)

    def stats(self) -> Dict[str, Any]:
        proc = run_cmd(["sccache", "--show-stats", "--stats-format=json"], env=self.env(), check=True)
        raw = json.loads(proc.stdout)
        st = raw.get("stats", {})
        hits_counts = st.get("cache_hits", {}).get("counts", {})
        misses_counts = st.get("cache_misses", {}).get("counts", {})
        hits = sum(hits_counts.values()) if isinstance(hits_counts, dict) else 0
        misses = sum(misses_counts.values()) if isinstance(misses_counts, dict) else 0
        cacheable_total = hits + misses
        hit_rate = (hits / cacheable_total * 100.0) if cacheable_total > 0 else None
        return {
            "compile_requests": st.get("compile_requests", 0),
            "requests_not_compile": st.get("requests_not_compile", 0),
            "requests_not_cacheable": st.get("requests_not_cacheable", 0),
            "requests_executed": st.get("requests_executed", 0),
            "cache_hits": hits,
            "cache_hits_by_lang": hits_counts,
            "cache_misses": misses,
            "cache_misses_by_lang": misses_counts,
            "cache_writes": st.get("cache_writes", 0),
            "cache_write_errors": st.get("cache_write_errors", 0),
            "cache_read_errors": st.get("cache_read_errors", 0),
            "non_cacheable_compilations": st.get("non_cacheable_compilations", 0),
            "not_cached": st.get("not_cached", {}),
            "cache_hit_rate_pct": round(hit_rate, 2) if hit_rate is not None else None,
            "cache_location": raw.get("cache_location"),
            "cache_size_bytes": raw.get("cache_size"),
        }

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        run_cmd(["sccache", "--stop-server"], env=self.env(), check=False)


def _write_zig_project(ws_dir: str) -> None:
    os.makedirs(os.path.join(ws_dir, "src"), exist_ok=True)
    with open(os.path.join(ws_dir, "build.zig"), "w") as f:
        f.write(
            """const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core_mod.addCSourceFile(.{
        .file = b.path("src/c_helper.c"),
        .flags = &.{ "-O2", "-Wall" },
    });

    const exe = b.addExecutable(.{
        .name = "zig_bench_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "core", .module = core_mod }},
        }),
    });
    b.installArtifact(exe);
}
"""
        )

    with open(os.path.join(ws_dir, "src", "c_helper.c"), "w") as f:
        f.write(
            """#include <stdint.h>
#include <stddef.h>

uint64_t c_mix_block(const uint64_t *data, size_t n, uint64_t seed) {
    uint64_t h = seed ^ 0x9e3779b97f4a7c15ULL;
    for (size_t i = 0; i < n; ++i) {
        uint64_t v = data[i] + h + (i * 1315423911ULL);
        v = (v ^ (v >> 30)) * 0xbf58476d1ce4e5b9ULL;
        v = (v ^ (v >> 27)) * 0x94d049bb133111ebULL;
        h ^= v ^ (v >> 31);
    }
    return h;
}

uint64_t c_matrix_trace(uint64_t seed, size_t dim) {
    uint64_t sum = 0;
    for (size_t r = 0; r < dim; ++r) {
        for (size_t c = 0; c < dim; ++c) {
            uint64_t a = (seed + r * 31ULL + c * 17ULL) ^ (c << 3);
            uint64_t b = (seed ^ (c * 13ULL + r * 29ULL)) + 7ULL;
            if (r == c) sum += a * b;
            else sum ^= (a + b) >> 1;
        }
    }
    return sum;
}
"""
        )

    imports = []
    calls = []
    for i in range(12):
        imports.append('const m%02d = @import("mod_%02d.zig");' % (i, i))
        calls.append("    acc ^= m%02d.process(u64, seed +%% %d);" % (i, i * 19 + 1))
        with open(os.path.join(ws_dir, "src", "mod_%02d.zig" % i), "w") as f:
            f.write(
                """pub fn foldSlice(comptime T: type, items: []const T, init_val: T) T {
    var acc: T = init_val;
    for (items, 0..) |v, idx| {
        const k: T = @as(T, @intCast((idx * %d + %d) %% 251));
        acc = (acc *%% (k | 1)) ^ (v +%% (acc >> 3));
    }
    return acc;
}

pub fn process(comptime T: type, seed: T) T {
    var buf: [64]T = undefined;
    for (&buf, 0..) |*slot, idx| {
        slot.* = (seed +%% @as(T, @intCast(idx * %d + 11))) *%% @as(T, %d);
    }
    var acc = seed;
    inline for (0..6) |round| {
        acc ^= foldSlice(T, &buf, acc +%% @as(T, round * 37 + %d));
    }
    return acc;
}
"""
                % (i + 7, i * 13 + 5, i * 3 + 5, i * 2 + 101, i + 1)
            )

    with open(os.path.join(ws_dir, "src", "root.zig"), "w") as f:
        f.write(
            "\n".join(imports)
            + """

extern fn c_mix_block(data: [*]const u64, n: usize, seed: u64) u64;
extern fn c_matrix_trace(seed: u64, dim: usize) u64;

pub fn runAll(seed: u64) u64 {
    var acc: u64 = seed;
"""
            + "\n".join(calls)
            + """
    const vals = [_]u64{ acc, seed ^ 0x55aa, acc +% 17, seed *% 31 };
    acc ^= c_mix_block(&vals, vals.len, seed);
    acc ^= c_matrix_trace(acc, 16);
    return acc;
}
"""
        )

    with open(os.path.join(ws_dir, "src", "main.zig"), "w") as f:
        f.write(
            """const std = @import("std");
const core = @import("core");

pub fn main() void {
    const out = core.runAll(0x12345678);
    std.debug.print("zig_bench={x}\\n", .{out});
}
"""
        )


def bench_zig_cache(base_dir: str) -> Dict[str, Any]:
    print("[3a/3] Benchmarking Zig 0.16.0 cross-path cache (ZIG_GLOBAL_CACHE_DIR + C unit) ...", flush=True)
    root = os.path.join(base_dir, "cache_zig")
    remove_tree(root)
    ws1 = os.path.join(root, "ws1")
    ws2 = os.path.join(root, "ws2")
    _write_zig_project(ws1)
    clone_dir_shortcircuit(ws1, ws2, set())

    results: Dict[str, Any] = {}
    for opt_mode in ("Debug", "ReleaseSafe"):
        global_cache = os.path.join(root, "global_%s" % opt_mode)
        ws1_local = os.path.join(root, "local_ws1_%s" % opt_mode)
        ws2_local = os.path.join(root, "local_ws2_%s" % opt_mode)
        ws1_out = os.path.join(root, "out_ws1_%s" % opt_mode)
        ws2_out = os.path.join(root, "out_ws2_%s" % opt_mode)
        ws3_out = os.path.join(root, "out_ws3_%s" % opt_mode)
        os.makedirs(global_cache)

        env1 = dict(os.environ)
        env1["ZIG_GLOBAL_CACHE_DIR"] = global_cache
        env1["ZIG_LOCAL_CACHE_DIR"] = ws1_local

        t0 = time.perf_counter()
        run_cmd(["zig", "build", "-Doptimize=%s" % opt_mode, "--cache-dir", ws1_local, "-p", ws1_out], cwd=ws1, env=env1)
        ws1_ms = (time.perf_counter() - t0) * 1000.0
        _, gc_bytes_after_ws1, _ = dir_logical_and_alloc_bytes(global_cache)
        _, lc1_bytes, _ = dir_logical_and_alloc_bytes(ws1_local)
        gc_entries_after_ws1 = len(os.listdir(os.path.join(global_cache, "o"))) if os.path.isdir(os.path.join(global_cache, "o")) else 0
        lc1_entries = len(os.listdir(os.path.join(ws1_local, "o"))) if os.path.isdir(os.path.join(ws1_local, "o")) else 0

        # Build ws2 from a completely distinct absolute path with isolated empty ZIG_LOCAL_CACHE_DIR
        env2 = dict(os.environ)
        env2["ZIG_GLOBAL_CACHE_DIR"] = global_cache
        env2["ZIG_LOCAL_CACHE_DIR"] = ws2_local
        t0 = time.perf_counter()
        run_cmd(["zig", "build", "-Doptimize=%s" % opt_mode, "--cache-dir", ws2_local, "-p", ws2_out], cwd=ws2, env=env2)
        ws2_ms = (time.perf_counter() - t0) * 1000.0
        _, gc_bytes_after_ws2, _ = dir_logical_and_alloc_bytes(global_cache)
        _, lc2_bytes, _ = dir_logical_and_alloc_bytes(ws2_local)
        gc_entries_after_ws2 = len(os.listdir(os.path.join(global_cache, "o"))) if os.path.isdir(os.path.join(global_cache, "o")) else 0
        lc2_entries = len(os.listdir(os.path.join(ws2_local, "o"))) if os.path.isdir(os.path.join(ws2_local, "o")) else 0
        ws2_has_dot_zig_cache = os.path.exists(os.path.join(ws2, ".zig-cache"))

        out1 = run_cmd([os.path.join(ws1_out, "bin", "zig_bench_app")]).stderr.strip()
        out2 = run_cmd([os.path.join(ws2_out, "bin", "zig_bench_app")]).stderr.strip()

        # Control: build ws2 reusing ws1's local cache directly
        t0 = time.perf_counter()
        run_cmd(["zig", "build", "-Doptimize=%s" % opt_mode, "--cache-dir", ws1_local, "-p", ws3_out], cwd=ws2, env=env2)
        ws2_shared_local_ms = (time.perf_counter() - t0) * 1000.0

        # Touch 1 zig module in ws2 to measure incremental rebuild + relink
        with open(os.path.join(ws2, "src", "mod_00.zig"), "a") as f:
            f.write("\n// edit\n")
        t0 = time.perf_counter()
        run_cmd(["zig", "build", "-Doptimize=%s" % opt_mode, "--cache-dir", ws2_local, "-p", ws2_out], cwd=ws2, env=env2)
        ws2_edit_ms = (time.perf_counter() - t0) * 1000.0

        # Restore mod_00.zig cleanly for next optimize mode iteration
        _write_zig_project(ws2)

        gc_new_o_entries = gc_entries_after_ws2 - gc_entries_after_ws1
        gc_delta_bytes = gc_bytes_after_ws2 - gc_bytes_after_ws1
        results[opt_mode] = {
            "ws1_cold_ms": round(ws1_ms, 2),
            "ws2_warm_isolated_local_ms": round(ws2_ms, 2),
            "ws2_reusing_ws1_local_ms": round(ws2_shared_local_ms, 2),
            "ws2_1file_edit_ms": round(ws2_edit_ms, 2),
            "speedup_isolated_local_x": round(ws1_ms / ws2_ms, 2) if ws2_ms > 0 else None,
            "speedup_shared_local_x": round(ws1_ms / ws2_shared_local_ms, 2) if ws2_shared_local_ms > 0 else None,
            "global_cache_bytes_after_ws1": gc_bytes_after_ws1,
            "global_cache_bytes_after_ws2": gc_bytes_after_ws2,
            "global_cache_delta_bytes_on_ws2": gc_delta_bytes,
            "global_cache_o_entries_ws1": gc_entries_after_ws1,
            "global_cache_o_entries_ws2": gc_entries_after_ws2,
            "global_cache_new_o_entries_ws2": gc_new_o_entries,
            "local_cache_ws1_bytes": lc1_bytes,
            "local_cache_ws1_o_entries": lc1_entries,
            "local_cache_ws2_bytes": lc2_bytes,
            "local_cache_ws2_o_entries": lc2_entries,
            "ws2_has_dot_zig_cache": ws2_has_dot_zig_cache,
            "outputs_match": out1 == out2,
        }
        print(
            "     Zig %-12s ws1=%7.1f ms  ws2_iso=%7.1f ms (%.2fx)  ws2_shared_loc=%7.1f ms (%.2fx)  edit=%6.1f ms  global_o=%d local_o=%d  gc_delta=%d B"
            % (
                opt_mode, ws1_ms, ws2_ms, results[opt_mode]["speedup_isolated_local_x"] or 0,
                ws2_shared_local_ms, results[opt_mode]["speedup_shared_local_x"] or 0,
                ws2_edit_ms, gc_entries_after_ws2, lc2_entries, gc_delta_bytes,
            ),
            flush=True,
        )

    remove_tree(root)
    return results


def _write_cpp_project(ws_dir: str, num_tus: int = 25) -> None:
    os.makedirs(os.path.join(ws_dir, "src"), exist_ok=True)
    with open(os.path.join(ws_dir, "src", "common.hpp"), "w") as f:
        f.write(
            """#pragma once
#include <algorithm>
#include <array>
#include <cstdint>
#include <functional>
#include <map>
#include <numeric>
#include <string>
#include <unordered_map>
#include <vector>

#define BENCH_SRC_TAG (__FILE__)

namespace bench {

template <typename T, std::size_t N>
struct Matrix {
    std::array<T, N * N> data{};
    T& at(std::size_t r, std::size_t c) { return data[r * N + c]; }
    const T& at(std::size_t r, std::size_t c) const { return data[r * N + c]; }

    Matrix mul(const Matrix& rhs) const {
        Matrix out{};
        for (std::size_t i = 0; i < N; ++i) {
            for (std::size_t k = 0; k < N; ++k) {
                T aik = at(i, k);
                for (std::size_t j = 0; j < N; ++j) {
                    out.at(i, j) += aik * rhs.at(k, j);
                }
            }
        }
        return out;
    }
};

template <typename T>
uint64_t pipeline_hash(const std::vector<T>& xs, const char* tag) {
    std::map<T, int> freq;
    std::unordered_map<std::string, uint64_t> buckets;
    uint64_t h = 1469598103934665603ULL;
    for (const auto& v : xs) {
        freq[v] += 1;
        h ^= static_cast<uint64_t>(v);
        h *= 1099511628211ULL;
    }
    for (const char* p = tag; *p; ++p) {
        h ^= static_cast<uint64_t>(static_cast<unsigned char>(*p));
        h *= 1099511628211ULL;
    }
    buckets[std::to_string(freq.size())] = h;
    return std::accumulate(buckets.begin(), buckets.end(), uint64_t{0},
        [](uint64_t a, const auto& kv) { return a ^ kv.second; });
}

} // namespace bench
"""
        )

    tu_names = []
    decls = []
    calls = []
    for i in range(num_tus):
        fn = "tu_%02d.cpp" % i
        tu_names.append("src/" + fn)
        decls.append("uint64_t run_tu_%02d(uint64_t seed);" % i)
        calls.append("    acc ^= run_tu_%02d(acc + %dULL);" % (i, i * 17 + 1))
        with open(os.path.join(ws_dir, "src", fn), "w") as f:
            f.write(
                """#include "common.hpp"

uint64_t run_tu_%02d(uint64_t seed) {
    bench::Matrix<uint64_t, 8> a, b;
    for (std::size_t r = 0; r < 8; ++r) {
        for (std::size_t c = 0; c < 8; ++c) {
            a.at(r, c) = (seed + r * %dULL + c * 7ULL) ^ (c + 3ULL);
            b.at(r, c) = (seed ^ (r * 11ULL + c * %dULL)) + 1ULL;
        }
    }
    auto c = a.mul(b);
    std::vector<uint64_t> xs(c.data.begin(), c.data.end());
    std::sort(xs.begin(), xs.end());
    std::vector<int64_t> ys;
    ys.reserve(xs.size());
    for (auto v : xs) ys.push_back(static_cast<int64_t>(v %% 997ULL));
    std::sort(ys.begin(), ys.end(), std::greater<int64_t>());
    return bench::pipeline_hash(xs, BENCH_SRC_TAG) ^ bench::pipeline_hash(ys, "%s");
}
"""
                % (i, i + 5, i * 2 + 13, fn)
            )

    with open(os.path.join(ws_dir, "src", "main.cpp"), "w") as f:
        f.write(
            '#include <cstdint>\n#include <iostream>\n'
            + "\n".join(decls)
            + "\nint main() {\n    uint64_t acc = 42;\n"
            + "\n".join(calls)
            + '\n    std::cout << "cpp_bench=" << std::hex << acc << "\\n";\n    return 0;\n}\n'
        )

    with open(os.path.join(ws_dir, "CMakeLists.txt"), "w") as f:
        f.write(
            "cmake_minimum_required(VERSION 3.20)\n"
            "project(metafs_cpp_bench LANGUAGES CXX)\n"
            "set(CMAKE_CXX_STANDARD 17)\n"
            "set(CMAKE_CXX_STANDARD_REQUIRED ON)\n"
            "add_library(bench_lib STATIC\n    "
            + "\n    ".join(tu_names)
            + "\n)\n"
            "add_executable(bench_app src/main.cpp)\n"
            "target_link_libraries(bench_app PRIVATE bench_lib)\n"
        )


def _parse_ninja_log(build_dir: str) -> Dict[str, Any]:
    log_path = os.path.join(build_dir, ".ninja_log")
    if not os.path.exists(log_path):
        return {}
    # Keep latest entry per output target
    entries: Dict[str, Tuple[int, int]] = {}
    with open(log_path, "r") as f:
        for line in f:
            if line.startswith("#") or not line.strip():
                continue
            parts = line.rstrip("\n").split("\t")
            if len(parts) < 4:
                continue
            start_ms, end_ms, _, output = int(parts[0]), int(parts[1]), parts[2], parts[3]
            entries[output] = (start_ms, end_ms)
    compile_cpu_ms = 0
    compile_wall_end = 0
    compile_wall_start = None
    link_cpu_ms = 0
    link_span_ms = 0
    link_start = None
    link_end = 0
    obj_count = 0
    for out, (s, e) in entries.items():
        dur = max(0, e - s)
        if out.endswith(".o"):
            obj_count += 1
            compile_cpu_ms += dur
            compile_wall_start = s if compile_wall_start is None else min(compile_wall_start, s)
            compile_wall_end = max(compile_wall_end, e)
        else:
            link_cpu_ms += dur
            link_start = s if link_start is None else min(link_start, s)
            link_end = max(link_end, e)
    compile_span = (compile_wall_end - compile_wall_start) if compile_wall_start is not None else 0
    link_span_ms = (link_end - link_start) if link_start is not None else 0
    return {
        "object_targets": obj_count,
        "compile_cpu_sum_ms": compile_cpu_ms,
        "compile_wall_span_ms": compile_span,
        "archive_link_cpu_sum_ms": link_cpu_ms,
        "archive_link_wall_span_ms": link_span_ms,
        "total_ninja_span_ms": max(compile_wall_end, link_end),
    }


def bench_cpp_cache(base_dir: str) -> Dict[str, Any]:
    print("[3b/3] Benchmarking C/C++ (CMake + Ninja + clang++ + sccache; ccache=MISSING) ...", flush=True)
    root = os.path.join(base_dir, "cache_cpp")
    remove_tree(root)
    ws1 = os.path.join(root, "ws1")
    ws2 = os.path.join(root, "ws2")
    _write_cpp_project(ws1, num_tus=25)
    clone_dir_shortcircuit(ws1, ws2, set())

    res: Dict[str, Any] = {
        "ccache_status": cmd_version(["ccache", "--version"]),
        "compiler_launcher_tested": "sccache",
        "num_translation_units": 26,
    }

    # Second variant with __FILE__ replaced by static string literal to isolate flag vs macro hashing
    ws1_nofile = os.path.join(root, "ws1_nofile")
    ws2_nofile = os.path.join(root, "ws2_nofile")
    _write_cpp_project(ws1_nofile, num_tus=25)
    hp = os.path.join(ws1_nofile, "src", "common.hpp")
    with open(hp, "r") as f:
        hp_txt = f.read()
    with open(hp, "w") as f:
        f.write(hp_txt.replace("(__FILE__)", '("static_tag")'))
    clone_dir_shortcircuit(ws1_nofile, ws2_nofile, set())

    cases = [
        ("design_ffile_prefix_map_direct_true", ws1, ws2, True, "true", False),
        ("ffile_prefix_map_direct_false", ws1, ws2, True, "false", False),
        ("no_prefix_map_with_FILE_direct_false", ws1, ws2, False, "false", False),
        ("no_prefix_map_no_FILE_direct_false", ws1_nofile, ws2_nofile, False, "false", False),
        ("no_prefix_map_no_FILE_direct_true", ws1_nofile, ws2_nofile, False, "true", False),
        ("same_ws_sanity_direct_true", ws1, ws1, False, "true", True),
    ]

    for label, src1, src2, use_remap, direct_mode, same_ws in cases:
        cache_dir = os.path.join(root, "sccache_%s" % label)
        with SccacheSession(cache_dir) as sc:
            run_data: Dict[str, Any] = {
                "use_ffile_prefix_map": use_remap,
                "sccache_direct": direct_mode,
                "has_file_macro": (src1 == ws1),
                "same_workspace_control": same_ws,
            }
            for ws_label, ws_path in (("ws1_cold", src1), ("ws2_warm", src2)):
                sc.zero_stats()
                build_dir = os.path.join(root, "build_%s_%s" % (label, ws_label))
                remove_tree(build_dir)
                cxx_flags = "-O2 -g"
                if use_remap:
                    cxx_flags += " -ffile-prefix-map=%s=/metafs/ws" % ws_path
                env = sc.env({"SCCACHE_DIRECT": direct_mode, "SCCACHE_BASEDIRS": ws_path})
                t_cfg0 = time.perf_counter()
                run_cmd(
                    [
                        "cmake", "-S", ws_path, "-B", build_dir, "-G", "Ninja",
                        "-DCMAKE_CXX_COMPILER=clang++",
                        "-DCMAKE_CXX_COMPILER_LAUNCHER=sccache",
                        "-DCMAKE_CXX_FLAGS=%s" % cxx_flags,
                    ],
                    env=env,
                )
                cfg_ms = (time.perf_counter() - t_cfg0) * 1000.0
                t_b0 = time.perf_counter()
                run_cmd(["cmake", "--build", build_dir], env=env)
                build_ms = (time.perf_counter() - t_b0) * 1000.0
                st = sc.stats()
                ninja_breakdown = _parse_ninja_log(build_dir)
                build_kb = dir_du_kb(build_dir)
                run_data[ws_label] = {
                    "configure_ms": round(cfg_ms, 2),
                    "build_wall_ms": round(build_ms, 2),
                    "total_ms": round(cfg_ms + build_ms, 2),
                    "build_dir_bytes": build_kb * 1024,
                    "ninja_breakdown": ninja_breakdown,
                    "sccache_stats": st,
                }
            w1 = run_data["ws1_cold"]["build_wall_ms"]
            w2 = run_data["ws2_warm"]["build_wall_ms"]
            run_data["build_speedup_x"] = round(w1 / w2, 2) if w2 > 0 else None
            print(
                "     C++ %-38s ws1=%7.1f ms  ws2=%7.1f ms (%.2fx)  hit=%s%% (%d/%d)"
                % (
                    label, w1, w2, run_data["build_speedup_x"] or 0,
                    run_data["ws2_warm"]["sccache_stats"]["cache_hit_rate_pct"],
                    run_data["ws2_warm"]["sccache_stats"]["cache_hits"],
                    run_data["ws2_warm"]["sccache_stats"]["cache_hits"] + run_data["ws2_warm"]["sccache_stats"]["cache_misses"],
                ),
                flush=True,
            )
            res[label] = run_data

    remove_tree(root)
    return res


def _ccache_stats(env: Dict[str, str]) -> Dict[str, Any]:
    proc = run_cmd(["ccache", "--print-stats", "--format=json"], env=env, check=True)
    raw = json.loads(proc.stdout)
    direct_hits = int(raw.get("direct_cache_hit", 0))
    preproc_hits = int(raw.get("preprocessed_cache_hit", 0))
    misses = int(raw.get("cache_miss", 0))
    hits = direct_hits + preproc_hits
    total = hits + misses
    return {
        "direct_cache_hit": direct_hits,
        "direct_cache_miss": int(raw.get("direct_cache_miss", 0)),
        "preprocessed_cache_hit": preproc_hits,
        "preprocessed_cache_miss": int(raw.get("preprocessed_cache_miss", 0)),
        "cache_hits": hits,
        "cache_misses": misses,
        "total_cacheable": total,
        "cache_hit_rate_pct": round(hits / total * 100.0, 2) if total > 0 else None,
        "direct_hit_rate_pct": round(direct_hits / total * 100.0, 2) if total > 0 else None,
        "local_storage_hit": int(raw.get("local_storage_hit", 0)),
        "local_storage_miss": int(raw.get("local_storage_miss", 0)),
        "local_storage_write": int(raw.get("local_storage_write", 0)),
        "cache_size_kibibyte": int(raw.get("cache_size_kibibyte", 0)),
        "files_in_cache": int(raw.get("files_in_cache", 0)),
        "unsupported_compiler_option": int(raw.get("unsupported_compiler_option", 0)),
        "compile_failed": int(raw.get("compile_failed", 0)),
    }


def bench_cpp_ccache(base_dir: str) -> Dict[str, Any]:
    ccache_ver = cmd_version(["ccache", "--version"])
    if ccache_ver == "MISSING":
        return {"ccache_status": "MISSING", "skipped": True}

    print("[3b-ccache] Benchmarking C/C++ (CMake + Ninja + clang++ + %s) ..." % ccache_ver, flush=True)
    root = os.path.join(base_dir, "cache_cpp_ccache")
    remove_tree(root)
    ws1 = os.path.join(root, "ws1")
    ws2 = os.path.join(root, "ws2")
    _write_cpp_project(ws1, num_tus=25)
    clone_dir_shortcircuit(ws1, ws2, set())

    ws1_nofile = os.path.join(root, "ws1_nofile")
    ws2_nofile = os.path.join(root, "ws2_nofile")
    _write_cpp_project(ws1_nofile, num_tus=25)
    hp = os.path.join(ws1_nofile, "src", "common.hpp")
    with open(hp, "r") as f:
        hp_txt = f.read()
    with open(hp, "w") as f:
        f.write(hp_txt.replace("(__FILE__)", '("static_tag")'))
    clone_dir_shortcircuit(ws1_nofile, ws2_nofile, set())

    res: Dict[str, Any] = {
        "ccache_status": ccache_ver,
        "compiler_launcher_tested": "ccache",
        "num_translation_units": 26,
        "sloppiness": "pch_defines,time_macros,locale",
        "nohashdir": True,
        "basedir_mode": "realpath(ws)",
    }

    cases = [
        ("inws_design_ffile_prefix_map_with_FILE", ws1, ws2, True, True, True),
        ("inws_no_prefix_map_with_FILE", ws1, ws2, False, True, True),
        ("inws_no_prefix_map_no_FILE", ws1_nofile, ws2_nofile, False, False, True),
        ("outws_ephemeral_trap_no_prefix_no_FILE", ws1_nofile, ws2_nofile, False, False, False),
    ]

    for label, src1, src2, use_remap, has_file_macro, in_ws_build in cases:
        cache_dir = os.path.join(root, "ccache_%s" % label)
        os.makedirs(cache_dir, exist_ok=True)
        run_data: Dict[str, Any] = {
            "use_ffile_prefix_map": use_remap,
            "has_file_macro": has_file_macro,
            "build_dir_inside_ws": in_ws_build,
        }
        for ws_label, ws_path in (("ws1_cold", src1), ("ws2_warm", src2)):
            ws_real = os.path.realpath(ws_path)
            env = dict(os.environ)
            env["CCACHE_DIR"] = cache_dir
            env["CCACHE_BASEDIR"] = ws_real
            env["CCACHE_NOHASHDIR"] = "true"
            env["CCACHE_SLOPPINESS"] = "pch_defines,time_macros,locale"
            run_cmd(["ccache", "--zero-stats"], env=env, check=True)

            build_dir = os.path.join(ws_real, "build") if in_ws_build else os.path.join(root, "build_%s_%s" % (label, ws_label))
            remove_tree(build_dir)
            cxx_flags = "-O2 -g"
            if use_remap:
                cxx_flags += " -ffile-prefix-map=%s=/metafs/ws" % ws_real
            t_cfg0 = time.perf_counter()
            run_cmd(
                [
                    "cmake", "-S", ws_real, "-B", build_dir, "-G", "Ninja",
                    "-DCMAKE_CXX_COMPILER=clang++",
                    "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache",
                    "-DCMAKE_CXX_FLAGS=%s" % cxx_flags,
                ],
                env=env,
            )
            cfg_ms = (time.perf_counter() - t_cfg0) * 1000.0
            t_b0 = time.perf_counter()
            run_cmd(["cmake", "--build", build_dir], env=env)
            build_ms = (time.perf_counter() - t_b0) * 1000.0
            st = _ccache_stats(env)
            ninja_breakdown = _parse_ninja_log(build_dir)
            build_kb = dir_du_kb(build_dir)
            run_data[ws_label] = {
                "configure_ms": round(cfg_ms, 2),
                "build_wall_ms": round(build_ms, 2),
                "total_ms": round(cfg_ms + build_ms, 2),
                "build_dir_bytes": build_kb * 1024,
                "ninja_breakdown": ninja_breakdown,
                "ccache_stats": st,
            }
        w1 = run_data["ws1_cold"]["build_wall_ms"]
        w2 = run_data["ws2_warm"]["build_wall_ms"]
        run_data["build_speedup_x"] = round(w1 / w2, 2) if w2 > 0 else None
        st2 = run_data["ws2_warm"]["ccache_stats"]
        print(
            "     ccache %-35s ws1=%7.1f ms  ws2=%7.1f ms (%.2fx)  hit=%s%% (direct=%d preproc=%d miss=%d / %d)"
            % (
                label, w1, w2, run_data["build_speedup_x"] or 0,
                st2["cache_hit_rate_pct"], st2["direct_cache_hit"],
                st2["preprocessed_cache_hit"], st2["cache_misses"], st2["total_cacheable"],
            ),
            flush=True,
        )
        res[label] = run_data

    remove_tree(root)
    return res


def _write_rust_workspace(ws_dir: str, num_lib_crates: int = 9) -> None:
    os.makedirs(ws_dir, exist_ok=True)
    # 1 proc-macro crate (zero external deps, raw proc_macro TokenStream)
    pm_dir = os.path.join(ws_dir, "bench_macros", "src")
    os.makedirs(pm_dir, exist_ok=True)
    with open(os.path.join(ws_dir, "bench_macros", "Cargo.toml"), "w") as f:
        f.write(
            '[package]\nname = "bench_macros"\nversion = "0.1.0"\nedition = "2021"\n\n'
            "[lib]\nproc-macro = true\n"
        )
    with open(os.path.join(pm_dir, "lib.rs"), "w") as f:
        f.write(
            """use proc_macro::TokenStream;

#[proc_macro_derive(BenchTag)]
pub fn derive_bench_tag(input: TokenStream) -> TokenStream {
    let s = input.to_string();
    let tokens: Vec<&str> = s.split_whitespace().collect();
    let mut name = "Unknown";
    for w in tokens.windows(2) {
        if w[0] == "struct" || w[0] == "enum" {
            name = w[1].trim_end_matches(|c: char| !c.is_alphanumeric() && c != '_');
            break;
        }
    }
    let expanded = format!(
        "impl {name} {{ pub fn bench_tag(&self) -> &'static str {{ \\"{name}\\" }} }}",
        name = name
    );
    expanded.parse().unwrap()
}
"""
        )

    members = ["bench_macros"]
    lib_names = [
        "lib_core", "lib_codec", "lib_graph", "lib_math", "lib_query",
        "lib_sched", "lib_storage", "lib_syntax", "lib_runtime",
    ][:num_lib_crates]

    for idx, name in enumerate(lib_names):
        cdir = os.path.join(ws_dir, name)
        os.makedirs(os.path.join(cdir, "src"), exist_ok=True)
        members.append(name)
        deps = ['bench_macros = { path = "../bench_macros" }']
        if idx > 0:
            deps.append('%s = { path = "../%s" }' % (lib_names[idx - 1], lib_names[idx - 1]))
        if idx > 2:
            deps.append('lib_core = { path = "../lib_core" }')
        with open(os.path.join(cdir, "Cargo.toml"), "w") as f:
            f.write(
                '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "2021"\n\n[dependencies]\n%s\n'
                % (name, "\n".join(deps))
            )

        # Put build.rs in lib_core to exercise OUT_DIR generation & rustc-env
        if name == "lib_core":
            with open(os.path.join(cdir, "build.rs"), "w") as f:
                f.write(
                    """use std::env;
use std::fs;
use std::path::Path;

fn main() {
    let out_dir = env::var("OUT_DIR").unwrap();
    let dest = Path::new(&out_dir).join("generated.rs");
    let mut code = String::from("pub const GENERATED_TABLE: [u64; 16] = [\\n");
    for i in 0u64..16 {
        code.push_str(&format!("    0x{:016x},\\n", i.wrapping_mul(0x9e3779b97f4a7c15) ^ 0x55aa));
    }
    code.push_str("];\\n");
    fs::write(&dest, code).unwrap();
    println!("cargo:rustc-env=METAFS_BENCH_BUILD_TAG=core_v1");
    println!("cargo:rerun-if-changed=build.rs");
}
"""
                )

        prev_call = ""
        if idx > 0:
            prev_call = "acc ^= %s::run_layer(acc ^ 0x%x);" % (lib_names[idx - 1], (idx + 1) * 97)
        gen_block = ""
        if name == "lib_core":
            gen_block = (
                'include!(concat!(env!("OUT_DIR"), "/generated.rs"));\n'
                'pub const BUILD_TAG: &str = env!("METAFS_BENCH_BUILD_TAG");\n'
                "pub fn gen_seed(x: u64) -> u64 { GENERATED_TABLE[(x as usize) % GENERATED_TABLE.len()] }\n"
            )

        body_methods = []
        for g in range(6):
            body_methods.append(
                """
pub fn transform_{idx}_{g}<T: Into<u64> + Copy>(xs: &[T], seed: u64) -> u64 {{
    let mut map: std::collections::BTreeMap<u64, u64> = std::collections::BTreeMap::new();
    let mut h = seed.wrapping_add({k});
    for (i, &item) in xs.iter().enumerate() {{
        let v = item.into().wrapping_mul({m}) ^ (i as u64).rotate_left({r});
        *map.entry(v % 127).or_insert(0) += v;
        h = h.wrapping_mul(0xbf58476d1ce4e5b9) ^ v;
    }}
    map.values().fold(h, |a, b| a.rotate_left(7) ^ b)
}}
""".format(idx=idx, g=g, k=(idx * 31 + g * 17 + 1), m=(idx * 2 + g * 4 + 13), r=(g % 11) + 1)
            )
        call_list = "\n    ".join(
            "acc ^= transform_%d_%d(&data, acc ^ %d);" % (idx, g, g * 11 + 3) for g in range(6)
        )
        with open(os.path.join(cdir, "src", "lib.rs"), "w") as f:
            f.write(
                """use bench_macros::BenchTag;
{gen_block}
#[derive(Debug, Clone, BenchTag)]
pub struct Node_{name} {{
    pub id: u64,
    pub payload: Vec<u64>,
}}

pub struct Ring_{name}<const N: usize> {{
    buf: [u64; N],
}}

impl<const N: usize> Ring_{name}<N> {{
    pub fn from_seed(seed: u64) -> Self {{
        let mut buf = [0u64; N];
        for (i, slot) in buf.iter_mut().enumerate() {{
            *slot = seed.wrapping_add((i as u64).wrapping_mul({mul}));
        }}
        Self {{ buf }}
    }}
    pub fn digest(&self) -> u64 {{
        self.buf.iter().enumerate().fold(0u64, |a, (i, &v)| a ^ v.rotate_left((i % 19) as u32))
    }}
}}
{methods}
pub fn run_layer(seed: u64) -> u64 {{
    let mut acc = seed;
    {prev_call}
    let ring = Ring_{name}::<32>::from_seed(acc);
    let data: Vec<u64> = (0u64..48).map(|i| i.wrapping_mul(acc | 1) ^ ring.digest()).collect();
    let node = Node_{name} {{ id: acc, payload: data.clone() }};
    acc ^= node.bench_tag().len() as u64;
    {call_list}
    acc
}}
""".format(
                    gen_block=gen_block,
                    name=name,
                    mul=idx * 13 + 7,
                    methods="\n".join(body_methods),
                    prev_call=prev_call,
                    call_list=call_list,
                )
            )

    # Binary crate linking all libs
    app_dir = os.path.join(ws_dir, "bench_app")
    os.makedirs(os.path.join(app_dir, "src"), exist_ok=True)
    members.append("bench_app")
    app_deps = ['bench_macros = { path = "../bench_macros" }'] + [
        '%s = { path = "../%s" }' % (nm, nm) for nm in lib_names
    ]
    with open(os.path.join(app_dir, "Cargo.toml"), "w") as f:
        f.write(
            '[package]\nname = "bench_app"\nversion = "0.1.0"\nedition = "2021"\n\n[dependencies]\n%s\n'
            % "\n".join(app_deps)
        )
    app_calls = "\n    ".join("acc ^= %s::run_layer(acc.wrapping_add(%d));" % (nm, i + 1) for i, nm in enumerate(lib_names))
    with open(os.path.join(app_dir, "src", "main.rs"), "w") as f:
        f.write(
            """use bench_macros::BenchTag;

#[derive(BenchTag)]
struct AppRoot;

fn main() {
    let mut acc = lib_core::gen_seed(7) ^ (lib_core::BUILD_TAG.len() as u64);
    let root = AppRoot;
    acc ^= root.bench_tag().len() as u64;
    %s
    println!("rust_bench={:x}", acc);
}
"""
            % app_calls
        )

    with open(os.path.join(ws_dir, "Cargo.toml"), "w") as f:
        f.write(
            '[workspace]\nresolver = "2"\nmembers = [\n'
            + ",\n".join('    "%s"' % m for m in members)
            + "\n]\n"
        )


def _run_cargo_timed(
    ws_dir: str,
    target_dir: str,
    env: Dict[str, str],
    release: bool = False,
) -> Tuple[float, Dict[str, Any]]:
    cmd = ["cargo", "build", "--offline", "--message-format=json"]
    if release:
        cmd.append("--release")
    e = dict(env)
    e["CARGO_TARGET_DIR"] = target_dir
    t0 = time.perf_counter()
    proc = subprocess.Popen(
        cmd,
        cwd=ws_dir,
        env=e,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    events: List[Tuple[float, str, List[str]]] = []
    assert proc.stdout is not None
    for line in proc.stdout:
        now_ms = (time.perf_counter() - t0) * 1000.0
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        reason = obj.get("reason")
        if reason == "compiler-artifact":
            tgt = obj.get("target", {})
            events.append((now_ms, tgt.get("name", ""), tgt.get("kind", [])))
        elif reason == "build-script-executed":
            pkg_id = obj.get("package_id", "")
            events.append((now_ms, pkg_id.split("/")[-1], ["build-script-run"]))
    stderr = proc.stderr.read() if proc.stderr else ""
    rc = proc.wait()
    total_ms = (time.perf_counter() - t0) * 1000.0
    if rc != 0:
        raise RuntimeError("cargo build failed (rc=%d):\n%s" % (rc, stderr[-2000:]))

    phase_last_ms: Dict[str, float] = {}
    counts: Dict[str, int] = {}
    for ts, name, kinds in events:
        if "build-script-run" in kinds:
            k = "build_script"
        elif "custom-build" in kinds:
            k = "build_script_compile"
        elif "proc-macro" in kinds:
            k = "proc_macro"
        elif "bin" in kinds:
            k = "bin_link"
        else:
            k = "lib"
        counts[k] = counts.get(k, 0) + 1
        phase_last_ms[k] = round(ts, 2)

    # Approximate bin tail after last lib artifact
    lib_end = phase_last_ms.get("lib", 0.0)
    bin_end = phase_last_ms.get("bin_link", total_ms)
    return total_ms, {
        "artifact_counts": counts,
        "phase_finish_ms": phase_last_ms,
        "bin_tail_after_last_lib_ms": round(max(0.0, bin_end - lib_end), 2),
        "target_dir_bytes": dir_du_kb(target_dir) * 1024,
    }


def _rust_env(
    sc: SccacheSession,
    ws_dir: str,
    incremental: str,
    use_remap: bool,
) -> Dict[str, str]:
    extra = {
        "RUSTC_WRAPPER": "sccache",
        "CARGO_INCREMENTAL": incremental,
    }
    if use_remap:
        extra["CARGO_ENCODED_RUSTFLAGS"] = "--remap-path-prefix=%s=/metafs/ws" % ws_dir
    else:
        extra["CARGO_ENCODED_RUSTFLAGS"] = ""
    return sc.env(extra)


def bench_rust_cache(base_dir: str) -> Dict[str, Any]:
    print("[3c/3] Benchmarking Rust (Cargo offline multi-crate + proc-macro + build.rs + sccache) ...", flush=True)
    root = os.path.join(base_dir, "cache_rust")
    remove_tree(root)
    ws1 = os.path.join(root, "ws1")
    ws2 = os.path.join(root, "ws2")
    _write_rust_workspace(ws1, num_lib_crates=9)
    clone_dir_shortcircuit(ws1, ws2, set())

    res: Dict[str, Any] = {
        "workspace_crates": {
            "proc_macro": 1,
            "lib_crates": 9,
            "lib_with_build_rs": "lib_core",
            "bin_crates": 1,
        }
    }

    # Test 1: Debug & Release with CARGO_INCREMENTAL=0 + --remap-path-prefix
    for profile, is_rel in (("debug", False), ("release", True)):
        cache_dir = os.path.join(root, "sccache_remap_%s" % profile)
        with SccacheSession(cache_dir) as sc:
            t1_dir = os.path.join(root, "target_ws1_remap_%s" % profile)
            t2_dir = os.path.join(root, "target_ws2_remap_%s" % profile)
            sc.zero_stats()
            w1_ms, w1_meta = _run_cargo_timed(ws1, t1_dir, _rust_env(sc, ws1, "0", True), release=is_rel)
            w1_st = sc.stats()

            sc.zero_stats()
            w2_ms, w2_meta = _run_cargo_timed(ws2, t2_dir, _rust_env(sc, ws2, "0", True), release=is_rel)
            w2_st = sc.stats()

            # Touch bottom-layer crate (lib_core) in ws2 and rebuild (relink/cascade overhead)
            core_lib = os.path.join(ws2, "lib_core", "src", "lib.rs")
            orig_core = open(core_lib, "r").read()
            with open(core_lib, "a") as f:
                f.write("\n// bottom-layer edit\n")
            sc.zero_stats()
            w2_edit_ms, w2_edit_meta = _run_cargo_timed(ws2, t2_dir, _rust_env(sc, ws2, "0", True), release=is_rel)
            w2_edit_st = sc.stats()
            with open(core_lib, "w") as f:
                f.write(orig_core)

            remove_tree(t1_dir)
            remove_tree(t2_dir)

            res["remap_%s" % profile] = {
                "ws1_cold_ms": round(w1_ms, 2),
                "ws1_meta": w1_meta,
                "ws1_sccache": w1_st,
                "ws2_warm_ms": round(w2_ms, 2),
                "ws2_meta": w2_meta,
                "ws2_sccache": w2_st,
                "speedup_x": round(w1_ms / w2_ms, 2) if w2_ms > 0 else None,
                "ws2_bottom_crate_edit_ms": round(w2_edit_ms, 2),
                "ws2_bottom_crate_edit_meta": w2_edit_meta,
                "ws2_bottom_crate_edit_sccache": w2_edit_st,
            }
            print(
                "     Rust %-10s (remap, inc=0) ws1=%7.1f ms  ws2=%7.1f ms (%.2fx)  edit=%7.1f ms  hit=%s%% (%d/%d)  non_cache=%d  target=%.1f MiB"
                % (
                    profile, w1_ms, w2_ms, res["remap_%s" % profile]["speedup_x"] or 0, w2_edit_ms,
                    w2_st["cache_hit_rate_pct"], w2_st["cache_hits"], w2_st["cache_hits"] + w2_st["cache_misses"],
                    w2_st["non_cacheable_compilations"] + w2_st["requests_not_cacheable"],
                    w2_meta["target_dir_bytes"] / (1024 ** 2),
                ),
                flush=True,
            )

    # Test 2: No --remap-path-prefix control (debug)
    cache_dir = os.path.join(root, "sccache_noremap_debug")
    with SccacheSession(cache_dir) as sc:
        t1_dir = os.path.join(root, "target_ws1_noremap")
        t2_dir = os.path.join(root, "target_ws2_noremap")
        sc.zero_stats()
        w1_ms, w1_meta = _run_cargo_timed(ws1, t1_dir, _rust_env(sc, ws1, "0", False), release=False)
        w1_st = sc.stats()
        sc.zero_stats()
        w2_ms, w2_meta = _run_cargo_timed(ws2, t2_dir, _rust_env(sc, ws2, "0", False), release=False)
        w2_st = sc.stats()
        remove_tree(t1_dir)
        remove_tree(t2_dir)
        res["noremap_debug_control"] = {
            "ws1_cold_ms": round(w1_ms, 2),
            "ws1_sccache": w1_st,
            "ws2_warm_ms": round(w2_ms, 2),
            "ws2_sccache": w2_st,
            "speedup_x": round(w1_ms / w2_ms, 2) if w2_ms > 0 else None,
        }
        print(
            "     Rust debug      (no remap)     ws1=%7.1f ms  ws2=%7.1f ms (%.2fx)  hit=%s%% (%d/%d)"
            % (
                w1_ms, w2_ms, res["noremap_debug_control"]["speedup_x"] or 0,
                w2_st["cache_hit_rate_pct"], w2_st["cache_hits"], w2_st["cache_hits"] + w2_st["cache_misses"],
            ),
            flush=True,
        )

    # Test 3: Same-workspace & external-dep controls to isolate sccache 0.15.0 hash-key rules
    cache_dir = os.path.join(root, "sccache_controls")
    with SccacheSession(cache_dir) as sc:
        t_same = os.path.join(root, "target_ctrl_same")
        t_diff = os.path.join(root, "target_ctrl_diff")
        remove_tree(t_same)
        sc.zero_stats()
        c0_ms, _ = _run_cargo_timed(ws1, t_same, _rust_env(sc, ws1, "0", False), release=False)
        c0_st = sc.stats()

        # Same ws1 + same target_dir (wiped) -> proves sccache hits 100% of cacheable crates
        remove_tree(t_same)
        sc.zero_stats()
        c1_ms, _ = _run_cargo_timed(ws1, t_same, _rust_env(sc, ws1, "0", False), release=False)
        c1_st = sc.stats()

        # Same ws1 + different target_dir -> proves target_dir path alone breaks sccache
        remove_tree(t_diff)
        sc.zero_stats()
        c2_ms, _ = _run_cargo_timed(ws1, t_diff, _rust_env(sc, ws1, "0", False), release=False)
        c2_st = sc.stats()

        remove_tree(t_same)
        remove_tree(t_diff)
        res["target_dir_isolation_controls"] = {
            "ws1_cold_td1_ms": round(c0_ms, 2),
            "ws1_cold_td1_sccache": c0_st,
            "ws1_clean_same_td1_ms": round(c1_ms, 2),
            "ws1_clean_same_td1_sccache": c1_st,
            "ws1_clean_diff_td2_ms": round(c2_ms, 2),
            "ws1_clean_diff_td2_sccache": c2_st,
        }
        print(
            "     Rust controls   same_td1_hit=%s%% (%d/%d)  diff_td2_hit=%s%% (%d/%d)"
            % (
                c1_st["cache_hit_rate_pct"], c1_st["cache_hits"], c1_st["cache_hits"] + c1_st["cache_misses"],
                c2_st["cache_hit_rate_pct"], c2_st["cache_hits"], c2_st["cache_hits"] + c2_st["cache_misses"],
            ),
            flush=True,
        )

    # Test 4: Fixed-path external dependency crate (simulating ~/.cargo/registry) across ws1 -> ws2
    ext_root = os.path.join(root, "ext_dep_test")
    ext_crate = os.path.join(ext_root, "ext_dep")
    os.makedirs(os.path.join(ext_crate, "src"), exist_ok=True)
    with open(os.path.join(ext_crate, "Cargo.toml"), "w") as f:
        f.write('[package]\nname = "ext_dep"\nversion = "0.1.0"\nedition = "2021"\n')
    with open(os.path.join(ext_crate, "src", "lib.rs"), "w") as f:
        f.write("pub fn ext_add(a: u64, b: u64) -> u64 { a.wrapping_add(b) }\n")
    ew1, ew2 = os.path.join(ext_root, "ws1"), os.path.join(ext_root, "ws2")
    _write_rust_workspace(ew1, num_lib_crates=3)
    with open(os.path.join(ew1, "bench_app", "Cargo.toml"), "a") as f:
        f.write('ext_dep = { path = "%s" }\n' % ext_crate)
    mp = os.path.join(ew1, "bench_app", "src", "main.rs")
    with open(mp, "r") as f:
        mt = f.read()
    with open(mp, "w") as f:
        f.write(mt.replace("println!", "acc ^= ext_dep::ext_add(acc, 9);\n    println!"))
    clone_dir_shortcircuit(ew1, ew2, set())

    with SccacheSession(os.path.join(root, "sccache_ext_dep")) as sc:
        et_same = os.path.join(ext_root, "target_same")
        et_diff = os.path.join(ext_root, "target_diff")
        remove_tree(et_same)
        sc.zero_stats()
        e1_ms, _ = _run_cargo_timed(ew1, et_same, _rust_env(sc, ew1, "0", False), release=False)
        e1_st = sc.stats()
        remove_tree(et_same)
        sc.zero_stats()
        e2_ms, _ = _run_cargo_timed(ew2, et_same, _rust_env(sc, ew2, "0", False), release=False)
        e2_st = sc.stats()
        remove_tree(et_diff)
        sc.zero_stats()
        e3_ms, _ = _run_cargo_timed(ew2, et_diff, _rust_env(sc, ew2, "0", False), release=False)
        e3_st = sc.stats()
        res["external_dep_cross_path_control"] = {
            "ws1_same_td_ms": round(e1_ms, 2),
            "ws1_same_td_sccache": e1_st,
            "ws2_same_td_ms": round(e2_ms, 2),
            "ws2_same_td_sccache": e2_st,
            "ws2_diff_td_ms": round(e3_ms, 2),
            "ws2_diff_td_sccache": e3_st,
        }
        print(
            "     Rust +ext_dep   ws2_same_td_hit=%s%% (%d/%d)  ws2_diff_td_hit=%s%% (%d/%d)"
            % (
                e2_st["cache_hit_rate_pct"], e2_st["cache_hits"], e2_st["cache_hits"] + e2_st["cache_misses"],
                e3_st["cache_hit_rate_pct"], e3_st["cache_hits"], e3_st["cache_hits"] + e3_st["cache_misses"],
            ),
            flush=True,
        )

    # Test 5: CARGO_INCREMENTAL=1 control check (expect hard failure in sccache 0.15.0!)
    cache_dir = os.path.join(root, "sccache_inc1_control")
    with SccacheSession(cache_dir) as sc:
        t1_dir = os.path.join(root, "target_ws1_inc1")
        inc_env = _rust_env(sc, ws1, "1", True)
        inc_env["CARGO_TARGET_DIR"] = t1_dir
        sc.zero_stats()
        proc = run_cmd(["cargo", "build", "--offline"], cwd=ws1, env=inc_env, check=False)
        inc_st = sc.stats()
        remove_tree(t1_dir)
        res["incremental_1_control"] = {
            "exit_code": proc.returncode,
            "prohibited_error_seen": "incremental compilation is prohibited" in (proc.stdout + proc.stderr),
            "stderr_excerpt": (proc.stderr.strip() or proc.stdout.strip())[-400:],
            "sccache": inc_st,
        }
        print(
            "     Rust inc=1 ctrl rc=%d  prohibited=%s  writes=%d  hits=%d"
            % (
                proc.returncode,
                res["incremental_1_control"]["prohibited_error_seen"],
                inc_st["cache_writes"],
                inc_st["cache_hits"],
            ),
            flush=True,
        )

    remove_tree(root)
    return res


def choose_base_dir(repo_root: str, requested: Optional[str]) -> str:
    if requested:
        os.makedirs(requested, exist_ok=True)
        return os.path.realpath(requested)
    repo_dev = os.stat(repo_root).st_dev
    cand = "/tmp/metafs-m0-bench"
    if os.stat("/tmp").st_dev == repo_dev:
        return os.path.realpath(cand)
    fallback = os.path.join(os.path.expanduser("~"), ".cache", "metafs-m0-bench")
    return os.path.realpath(fallback)


def main() -> int:
    parser = argparse.ArgumentParser(description="MetaFS M0 Empirical Benchmark Suite")
    default_repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
    parser.add_argument("--repo-root", default=default_repo_root)
    parser.add_argument("--base-dir", default=None, help="Temp directory on same volume as repo-root")
    parser.add_argument("--json-out", default=os.path.join(default_repo_root, "bench", "results_m0.json"))
    parser.add_argument("--sizes", default="1000,10000,50000", help="Comma-separated synthetic repo sizes")
    parser.add_argument("--sections", default="clone,git,zig,cpp,rust", help="Comma-separated sections")
    parser.add_argument("--ccache-only", action="store_true", help="Run only C++ ccache bench and merge into --json-out")
    parser.add_argument("--keep-temp", action="store_true", help="Do not delete temp dir on exit")
    args = parser.parse_args()

    sizes = [int(x.strip()) for x in args.sizes.split(",") if x.strip()]
    sections = set(x.strip() for x in args.sections.split(",") if x.strip())
    base_dir = choose_base_dir(args.repo_root, args.base_dir)
    remove_tree(base_dir)
    os.makedirs(base_dir, exist_ok=True)

    payload: Dict[str, Any] = {}
    try:
        if args.ccache_only:
            if os.path.exists(args.json_out):
                with open(args.json_out, "r") as f:
                    payload = json.load(f)
            cc_res = bench_cpp_ccache(base_dir)
            payload["cpp_ccache_bench"] = cc_res
            payload["ccache_supplement_timestamp_utc"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            if "environment" in payload and "tools" in payload["environment"]:
                payload["environment"]["tools"]["ccache"] = cc_res.get("ccache_status", "MISSING")
            if "cpp_cache_bench" in payload:
                payload["cpp_cache_bench"]["ccache_status_initial_run"] = payload["cpp_cache_bench"].get("ccache_status", "MISSING")
                payload["cpp_cache_bench"]["ccache_status"] = cc_res.get("ccache_status", "MISSING")
            os.makedirs(os.path.dirname(os.path.abspath(args.json_out)), exist_ok=True)
            with open(args.json_out, "w") as f:
                json.dump(payload, f, indent=2)
            print("Merged ccache results into %s" % args.json_out, flush=True)
            return 0

        payload["environment"] = collect_env_info(args.repo_root, base_dir)
        print("Environment: %s | %s | %d CPUs | %.1f GiB RAM | same_vol=%s (%s)" % (
            payload["environment"]["os"],
            payload["environment"]["cpu"],
            payload["environment"]["logical_cpus"],
            payload["environment"]["ram_gib"],
            payload["environment"]["same_volume"],
            base_dir,
        ), flush=True)
        print("Tools: %s" % json.dumps(payload["environment"]["tools"]), flush=True)

        if "clone" in sections or "git" in sections:
            payload["clonefile_bench"] = bench_clonefile(base_dir, sizes)
        if "git" in sections:
            payload["external_git_bench"] = bench_external_git(base_dir, sizes)
        if "zig" in sections:
            payload["zig_cache_bench"] = bench_zig_cache(base_dir)
        if "cpp" in sections:
            payload["cpp_cache_bench"] = bench_cpp_cache(base_dir)
            if payload["environment"]["tools"].get("ccache") != "MISSING":
                payload["cpp_ccache_bench"] = bench_cpp_ccache(base_dir)
        if "rust" in sections:
            payload["rust_cache_bench"] = bench_rust_cache(base_dir)

        os.makedirs(os.path.dirname(os.path.abspath(args.json_out)), exist_ok=True)
        with open(args.json_out, "w") as f:
            json.dump(payload, f, indent=2)
        print("Saved raw JSON results to %s" % args.json_out, flush=True)
    finally:
        if not args.keep_temp:
            remove_tree(base_dir)
            print("Cleaned up temp dir: %s" % base_dir, flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
