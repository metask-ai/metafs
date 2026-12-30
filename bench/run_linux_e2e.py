#!/usr/bin/env python3
"""Reproducible Linux Docker E2E verification for MetaFS (aarch64-linux-musl).

Usage:
    python3 bench/run_linux_e2e.py
    python3 bench/run_linux_e2e.py --bin /path/to/aarch64-linux-musl/metafs
"""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import textwrap

DEFAULT_TARBALL = "dist/metafs-1.0.0-aarch64-linux-musl.tar.gz"
DEFAULT_OUTPUT = "bench/results_v1_0_0_linux.json"
DEFAULT_IMAGE = "nginx:alpine"

INNER_SCRIPT = r"""
import json
import os
import re
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time

METAFS = "/opt/metafs/bin/metafs"
RESULTS = {}


def run(cmd, cwd=None, env=None, check=False):
    p = subprocess.run(cmd, cwd=cwd, env=env, text=True, capture_output=True)
    if check and p.returncode != 0:
        raise AssertionError(
            f"cmd failed rc={p.returncode}: {cmd}\nstdout={p.stdout}\nstderr={p.stderr}"
        )
    return p


def run_json(cmd, cwd=None, env=None, expect_rc=0):
    p = run(cmd, cwd=cwd, env=env)
    if p.returncode != expect_rc:
        raise AssertionError(
            f"expected rc={expect_rc}, got {p.returncode}: {cmd}\nstdout={p.stdout}\nstderr={p.stderr}"
        )
    parsed = json.loads(p.stdout)
    if parsed.get("schema_version") != 2:
        raise AssertionError(f"expected schema_version=2 for {cmd}, got {parsed}")
    return p, parsed


def read_proc_stat(pid):
    raw = open(f"/proc/{pid}/stat", "r").read()
    rparen = raw.rfind(")")
    rest = raw[rparen + 2 :].split()
    return rest[0], int(rest[2]), int(rest[19])


def read_btime():
    for line in open("/proc/stat", "r"):
        if line.startswith("btime "):
            return int(line.split()[1])
    raise RuntimeError("btime not found in /proc/stat")


def read_meminfo_and_cpus():
    mem = {}
    for line in open("/proc/meminfo", "r"):
        k, v = line.split(":", 1)
        mem[k.strip()] = int(v.strip().split()[0]) // 1024
    return mem["MemTotal"], mem["MemAvailable"], (os.cpu_count() or 1)


def main():
    mode = sys.argv[1]
    base = tempfile.mkdtemp(prefix="metafs_linux_")
    repo = os.path.join(base, "repo")
    home = os.path.join(base, "home")
    os.makedirs(repo)
    os.makedirs(home)
    env = os.environ.copy()
    env["METAFS_HOME"] = home
    env["GIT_AUTHOR_NAME"] = "Test"
    env["GIT_AUTHOR_EMAIL"] = "t@example.com"
    env["GIT_COMMITTER_NAME"] = "Test"
    env["GIT_COMMITTER_EMAIL"] = "t@example.com"

    try:
        uname = run(["uname", "-a"], check=True).stdout.strip()
        git_ver = run(["git", "--version"], check=True).stdout.strip()
        df_fs = run(["df", "-T", base], check=True).stdout.strip().splitlines()[-1]
        mem_tot, mem_avail, cpus = read_meminfo_and_cpus()
        RESULTS["env"] = {
            "mode": mode,
            "pid1": open("/proc/1/comm").read().strip(),
            "uname": uname,
            "git": git_ver,
            "df": df_fs,
            "mem_total_mib": mem_tot,
            "mem_avail_mib": mem_avail,
            "cpus": cpus,
        }

        # 1. version --json (with embedded 12-hex git_commit)
        _, ver = run_json([METAFS, "--version", "--json"], env=env)
        git_commit = ver["data"].get("git_commit", "")
        ver_ok = (
            ver["ok"] is True
            and ver["schema_version"] == 2
            and ver["data"]["version"] == "2.0.2"
            and ver["data"]["zig_version"] == "0.16.0"
            and ver["data"]["sqlite_version"] == "3.55.0"
            and bool(re.fullmatch(r"[0-9a-f]{12}|unknown", git_commit))
        )
        RESULTS["version_json"] = {"pass": ver_ok, "data": ver["data"]}

        # Setup git repo
        run(["git", "init", "-b", "main"], cwd=repo, env=env, check=True)
        open(os.path.join(repo, "hello.txt"), "w").write("hello-linux-v1\n")
        run(["git", "add", "hello.txt"], cwd=repo, env=env, check=True)
        run(["git", "commit", "-m", "init"], cwd=repo, env=env, check=True)

        # 2. init_and_fs_probe
        _, init_j = run_json([METAFS, "sys", "init", "--exclude", "build", "--json"], cwd=repo, env=env)
        init_ok = (
            init_j["ok"] is True
            and init_j["schema_version"] == 2
            and init_j["data"]["fs_type"] == "ext4_fallback"
            and init_j["data"]["cow_capability"] == "copy_fallback"
            and any("copy_fallback" in w for w in init_j["warnings"])
        )
        RESULTS["init_and_fs_probe"] = {
            "pass": init_ok,
            "fs_type": init_j["data"]["fs_type"],
            "cow_capability": init_j["data"]["cow_capability"],
            "warnings": init_j["warnings"],
        }

        # 3. create_and_backend
        _, cr_j = run_json([METAFS, "create", "ws1", "--json"], cwd=repo, env=env)
        ws1_path = cr_j["data"]["work_path"]
        ws1_id = cr_j["data"]["node_id"]
        _, list_j = run_json([METAFS, "ls", "--json"], cwd=repo, env=env)
        _, stat_j = run_json([METAFS, "status", "ws1", "--json"], cwd=repo, env=env)
        list_backend = [n["backend_used"] for n in list_j["data"]["workspaces"] if n["name"] == "ws1"][0]
        stat_backend = stat_j["data"]["backend_used"]
        backend_ok = (
            cr_j["data"]["backend_used"] == "copy_fallback"
            and list_backend == "copy_fallback"
            and stat_backend == "copy_fallback"
            and any("copy_fallback" in w for w in cr_j["warnings"])
        )
        RESULTS["create_and_backend"] = {
            "pass": backend_ok,
            "create_backend": cr_j["data"]["backend_used"],
            "list_backend": list_backend,
            "status_backend": stat_backend,
            "warnings": cr_j["warnings"],
        }

        # 4. pool_init_checks (valid dry-run + invalid path/symlink/non-empty dir guards)
        _, pool_ok_j = run_json(
            [METAFS, "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--dry-run", "--json"],
            cwd=repo,
            env=env,
        )
        _, pool_root = run_json(
            [METAFS, "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--path", "/", "--dry-run", "--json"],
            cwd=repo,
            env=env,
            expect_rc=2,
        )
        _, pool_dotdot = run_json(
            [METAFS, "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--path", "/tmp/..", "--dry-run", "--json"],
            cwd=repo,
            env=env,
            expect_rc=2,
        )
        sym_real = os.path.join(base, "real_parent")
        sym_link = os.path.join(base, "sym_parent")
        os.makedirs(sym_real)
        os.symlink(sym_real, sym_link)
        _, pool_sym_parent = run_json(
            [
                METAFS,
                "sys",
                "pool",
                "init",
                "--size",
                "512M",
                "--fs",
                "btrfs",
                "--path",
                os.path.join(sym_link, "pool"),
                "--dry-run",
                "--json",
            ],
            cwd=repo,
            env=env,
            expect_rc=2,
        )
        sym_mount = os.path.join(base, "sym_mount")
        sym_mount_target = os.path.join(base, "sym_mount_target")
        os.makedirs(sym_mount_target)
        os.symlink(sym_mount_target, sym_mount)
        _, pool_sym_mount = run_json(
            [METAFS, "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--path", sym_mount, "--dry-run", "--json"],
            cwd=repo,
            env=env,
            expect_rc=2,
        )
        non_empty_parent = os.path.join(base, "non_empty_parent")
        os.makedirs(non_empty_parent, mode=0o700)
        os.chmod(non_empty_parent, 0o700)
        non_empty_dir = os.path.join(non_empty_parent, "pool")
        os.makedirs(non_empty_dir, mode=0o700)
        open(os.path.join(non_empty_dir, "keep.txt"), "w").write("do not touch\n")
        fake_bin = os.path.join(base, "fake_bin")
        os.makedirs(fake_bin)
        mkfs_sentinel = os.path.join(base, "mkfs_called")
        mkfs_stub = os.path.join(fake_bin, "mkfs.btrfs")
        open(mkfs_stub, "w").write(f"#!/bin/sh\necho called > '{mkfs_sentinel}'\nexit 1\n")
        os.chmod(mkfs_stub, 0o755)
        stub_env = env.copy()
        stub_env["PATH"] = fake_bin + ":" + stub_env.get("PATH", "")
        _, pool_non_empty = run_json(
            [METAFS, "sys", "pool", "init", "--size", "512M", "--fs", "btrfs", "--path", non_empty_dir, "--json"],
            cwd=repo,
            env=stub_env,
            expect_rc=3,
        )
        pool_checks_ok = (
            pool_ok_j["ok"] is True
            and pool_ok_j["command"] == "sys pool init"
            and pool_ok_j["dry_run"] is True
            and pool_ok_j["data"]["fs_type"] == "btrfs"
            and pool_ok_j["data"]["size_bytes"] == 512 * 1024 * 1024
            and pool_ok_j["data"]["parent_cow_capability"] == "copy_fallback"
            and pool_ok_j["data"]["mounted"] is False
            and not os.path.exists(pool_ok_j["data"]["image_path"])
            and pool_root["error"]["code"] == "INVALID_PATH"
            and pool_dotdot["error"]["code"] == "INVALID_PATH"
            and pool_sym_parent["error"]["code"] == "INVALID_PATH"
            and pool_sym_mount["error"]["code"] == "INVALID_PATH"
            and pool_non_empty["error"]["code"] == "POOL_DIR_NOT_EMPTY"
            and not os.path.exists(mkfs_sentinel)
            and not os.path.exists(non_empty_dir + ".img")
        )
        RESULTS["pool_init_checks"] = {
            "pass": pool_checks_ok,
            "dry_run_data": pool_ok_j["data"],
            "root_err": pool_root["error"]["code"],
            "dotdot_err": pool_dotdot["error"]["code"],
            "sym_parent_err": pool_sym_parent["error"]["code"],
            "sym_mount_err": pool_sym_mount["error"]["code"],
            "non_empty_err": pool_non_empty["error"]["code"],
            "mkfs_stub_called": os.path.exists(mkfs_sentinel),
            "non_empty_img_created": os.path.exists(non_empty_dir + ".img"),
        }

        # 4b. pool_untrusted_parent (0o777 non-sticky parent must fail exit 2 UNTRUSTED_PARENT_DIR before mkfs)
        untrusted_parent = os.path.join(base, "untrusted_parent")
        os.makedirs(untrusted_parent)
        os.chmod(untrusted_parent, 0o777)
        untrusted_sentinel = os.path.join(base, "mkfs_untrusted_called")
        untrusted_bin = os.path.join(base, "untrusted_bin")
        os.makedirs(untrusted_bin)
        untrusted_mkfs = os.path.join(untrusted_bin, "mkfs.btrfs")
        open(untrusted_mkfs, "w").write(f"#!/bin/sh\necho called > '{untrusted_sentinel}'\nexit 1\n")
        os.chmod(untrusted_mkfs, 0o755)
        untrusted_env = env.copy()
        untrusted_env["PATH"] = untrusted_bin + ":" + untrusted_env.get("PATH", "")
        _, pool_untrusted = run_json(
            [
                METAFS,
                "sys",
                "pool",
                "init",
                "--size",
                "256M",
                "--fs",
                "btrfs",
                "--path",
                os.path.join(untrusted_parent, "pool"),
                "--json",
            ],
            cwd=repo,
            env=untrusted_env,
            expect_rc=2,
        )
        RESULTS["pool_untrusted_parent"] = {
            "pass": (
                pool_untrusted["error"]["code"] == "UNTRUSTED_PARENT_DIR"
                and not os.path.exists(untrusted_sentinel)
                and not os.path.exists(os.path.join(untrusted_parent, "pool.img"))
            ),
            "parent_mode": oct(os.stat(untrusted_parent).st_mode & 0o777),
            "error_code": pool_untrusted["error"]["code"],
            "mkfs_stub_called": os.path.exists(untrusted_sentinel),
            "img_created": os.path.exists(os.path.join(untrusted_parent, "pool.img")),
        }

        # 4c. pool_private_staging_linkat (0o700 staging dir + fchdir ./image.img + linkat + cleanup + mount exit 5)
        stage_parent = os.path.join(base, "stage_parent")
        os.makedirs(stage_parent, mode=0o700)
        os.chmod(stage_parent, 0o700)
        stage_pool = os.path.join(stage_parent, "pool")
        stage_log = os.path.join(base, "mkfs_stage.json")
        stage_bin = os.path.join(base, "stage_bin")
        os.makedirs(stage_bin)
        stage_mkfs = os.path.join(stage_bin, "mkfs.btrfs")
        open(stage_mkfs, "w").write(
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            f"open({stage_log!r}, 'w').write(json.dumps({{'cwd': os.getcwd(), 'argv': sys.argv, 'mode': oct(os.stat('.').st_mode & 0o777)}}))\n"
            "sys.exit(0)\n"
        )
        os.chmod(stage_mkfs, 0o755)
        stage_env = env.copy()
        stage_env["PATH"] = stage_bin + ":" + stage_env.get("PATH", "")
        _, pool_stage = run_json(
            [METAFS, "sys", "pool", "init", "--size", "256M", "--fs", "btrfs", "--path", stage_pool, "--json"],
            cwd=repo,
            env=stage_env,
            expect_rc=5,
        )
        stage_info = json.load(open(stage_log)) if os.path.exists(stage_log) else {}
        leftover_stages = [n for n in os.listdir(stage_parent) if n.startswith(".metafs-pool-stage-")]
        stage_img = stage_pool + ".img"
        stage_img_size = os.path.getsize(stage_img) if os.path.exists(stage_img) else -1
        RESULTS["pool_private_staging_linkat"] = {
            "pass": (
                stage_info.get("argv", [None, None, None])[1:] == ["-f", "./image.img"]
                and stage_info.get("mode") == "0o700"
                and os.path.dirname(stage_info.get("cwd", "")) == stage_parent
                and os.path.basename(stage_info.get("cwd", "")).startswith(".metafs-pool-stage-")
                and stage_img_size == 256 * 1024 * 1024
                and leftover_stages == []
                and pool_stage["error"]["code"] == "MOUNT_PERMISSION_REQUIRED"
            ),
            "mkfs_log": stage_info,
            "img_exists": os.path.exists(stage_img),
            "img_size_bytes": stage_img_size,
            "leftover_stages": leftover_stages,
            "error_code": pool_stage["error"]["code"],
        }

        # 5. linux_proc_meminfo_slot_sizing
        _, env_j = run_json([METAFS, "env", "ws1", "--json"], cwd=repo, env=env)
        got_jobs = env_j["data"]["build_jobs"]
        RESULTS["linux_proc_meminfo_slot_sizing"] = {
            "pass": isinstance(got_jobs, int) and 1 <= got_jobs <= cpus,
            "got_jobs": got_jobs,
            "mem_avail_mib": mem_avail,
            "cpus": cpus,
        }

        # 6. full_lifecycle (incl. CLI v2 pin/unpin, create --from, restore, export, hard-cut guards)
        _, v1_blk = run_json([METAFS, "list", "--json"], cwd=repo, env=env, expect_rc=2)
        _, force_blk = run_json([METAFS, "rm", "ws1", "--force", "--json"], cwd=repo, env=env, expect_rc=2)
        open(os.path.join(ws1_path, "hello.txt"), "w").write("hello-linux-v2\n")
        _, diff_j = run_json([METAFS, "diff", "ws1@base..ws1", "--stat", "--json"], cwd=repo, env=env)
        assert diff_j["data"]["files_changed"] == 1
        _, ck_j = run_json([METAFS, "snap", "ws1", "-m", "v2", "--json"], cwd=repo, env=env)
        assert ck_j["data"]["seq"] == 1
        _, pin_j = run_json([METAFS, "pin", "ws1@ckpt-1", "linux-save", "--json"], cwd=repo, env=env)
        assert pin_j["op_id"] is None
        _, fk_j = run_json([METAFS, "create", "ws2", "--from", "ws1@ckpt-1", "--json"], cwd=repo, env=env)
        ws2_path = fk_j["data"]["work_path"]
        _, ws2_stat_j = run_json([METAFS, "status", "ws2", "--json"], cwd=repo, env=env)
        _, ws2_list_j = run_json([METAFS, "ls", "--json"], cwd=repo, env=env)
        ws2_list_backend = [n["backend_used"] for n in ws2_list_j["data"]["workspaces"] if n["name"] == "ws2"][0]
        open(os.path.join(ws1_path, "hello.txt"), "w").write("hello-linux-v3\n")
        run_json([METAFS, "restore", "ws1", "ws1@ckpt-1", "--discard-changes", "--json"], cwd=repo, env=env)
        rb_txt = open(os.path.join(ws1_path, "hello.txt")).read().strip()
        run_json(
            [METAFS, "export", "ws1", "--branch", "metafs/linux-export", "-m", "export", "--json"],
            cwd=repo,
            env=env,
        )
        exp_txt = run(
            ["git", "show", "refs/heads/metafs/linux-export:hello.txt"], cwd=repo, env=env, check=True
        ).stdout.strip()
        RESULTS["full_lifecycle"] = {
            "pass": (
                v1_blk["error"]["code"] == "CLI_V1_REMOVED"
                and force_blk["error"]["code"] == "FORCE_FLAG_REMOVED"
                and rb_txt == "hello-linux-v2"
                and exp_txt == "hello-linux-v2"
                and os.path.exists(ws2_path)
                and fk_j["data"]["backend_used"] == "copy_fallback"
                and ws2_stat_j["data"]["backend_used"] == "copy_fallback"
                and ws2_list_backend == "copy_fallback"
                and any("copy_fallback" in w for w in fk_j["warnings"])
            ),
            "v1_removed_code": v1_blk["error"]["code"],
            "force_removed_code": force_blk["error"]["code"],
            "files_changed": diff_j["data"]["files_changed"],
            "rollback_txt": rb_txt,
            "export_txt": exp_txt,
            "fork_backend": fk_j["data"]["backend_used"],
            "fork_status_backend": ws2_stat_j["data"]["backend_used"],
            "fork_list_backend": ws2_list_backend,
            "fork_warnings": fk_j["warnings"],
        }

        # 7. exec_barrier_and_exit_42
        barrier_file = os.path.join(base, "barrier.txt")
        p_exec = run(
            [
                METAFS,
                "exec",
                "ws1",
                "--",
                "sh",
                "-c",
                f'printf "%s|%s" "$METAFS_NODE_ID" "$METAFS_BUILD_JOBS" > "{barrier_file}"; exit 42',
            ],
            cwd=repo,
            env=env,
        )
        b_txt = open(barrier_file).read()
        RESULTS["exec_barrier_and_exit_42"] = {
            "pass": p_exec.returncode == 42 and b_txt == f"{ws1_id}|{got_jobs}",
            "rc": p_exec.returncode,
            "barrier_txt": b_txt,
        }

        # 8. noslot_unpooled_exclusion
        db_path = os.path.join(home, "state.db")
        ready_f = os.path.join(base, "noslot.ready")
        noslot_pid_f = os.path.join(base, "noslot.pid")
        proc = subprocess.Popen(
            [
                METAFS,
                "exec",
                "ws1",
                "--no-slot",
                "--",
                "sh",
                "-c",
                f'echo $$ > "{noslot_pid_f}"; echo ready > "{ready_f}"; sleep 30',
            ],
            cwd=repo,
            env=env,
        )
        for _ in range(50):
            if os.path.exists(ready_f) and os.path.exists(noslot_pid_f):
                break
            time.sleep(0.05)
        assert os.path.exists(ready_f)
        conn = sqlite3.connect(db_path)
        rows = conn.execute(
            "SELECT holder_pid, pid_start_time_ms, holder_pgid, pgid_start_time_ms, lease_mode FROM build_slot_leases"
        ).fetchall()
        conn.close()
        _, rm_blk = run_json([METAFS, "rm", "ws1", "--discard-unexported", "--json"], cwd=repo, env=env, expect_rc=3)
        _, rb_blk = run_json([METAFS, "restore", "ws1", "ws1@base", "--discard-changes", "--json"], cwd=repo, env=env, expect_rc=3)
        try:
            os.kill(int(open(noslot_pid_f).read().strip()), signal.SIGKILL)
        except Exception:
            pass
        proc.wait(timeout=10)
        time.sleep(0.1)
        RESULTS["noslot_unpooled_exclusion"] = {
            "pass": (
                len(rows) == 1
                and rows[0][4] == "unpooled"
                and rm_blk["error"]["code"] == "ACTIVE_LEASE"
                and rb_blk["error"]["code"] == "ACTIVE_LEASE"
            ),
            "rows": rows,
            "rm_err": rm_blk["error"]["code"],
            "rb_err": rb_blk["error"]["code"],
        }

        # 9. sigkill_pgid_survival_and_proc_stat (incl. non-init zombie leader reclamation)
        leader_f = os.path.join(base, "leader.pid")
        grand_f = os.path.join(base, "grand.pid")
        wrap = subprocess.Popen(
            [
                METAFS,
                "exec",
                "ws1",
                "--",
                "sh",
                "-c",
                f'echo $$ > "{leader_f}"; sleep 60 & echo $! > "{grand_f}"; wait',
            ],
            cwd=repo,
            env=env,
        )
        for _ in range(50):
            if os.path.exists(leader_f) and os.path.exists(grand_f):
                break
            time.sleep(0.05)
        leader_pid = int(open(leader_f).read().strip())
        grand_pid = int(open(grand_f).read().strip())
        time.sleep(0.1)

        conn = sqlite3.connect(db_path)
        srow = conn.execute(
            "SELECT holder_pid, holder_pgid, pgid_start_time_ms FROM build_slot_leases"
        ).fetchone()
        conn.close()
        clk_tck = os.sysconf("SC_CLK_TCK")
        btime = read_btime()
        _, _, l_ticks = read_proc_stat(leader_pid)
        expected_pgid_start_ms = btime * 1000 + (l_ticks * 1000) // clk_tck
        diff_ms = abs(srow[2] - expected_pgid_start_ms)

        os.kill(wrap.pid, signal.SIGKILL)
        wrap.wait(timeout=10)
        time.sleep(0.2)
        _, doc_alive = run_json([METAFS, "sys", "doctor", "--repair", "--json"], cwd=repo, env=env)
        _, rm_alive = run_json([METAFS, "rm", "ws1", "--discard-unexported", "--json"], cwd=repo, env=env, expect_rc=3)

        os.kill(grand_pid, signal.SIGKILL)
        time.sleep(0.4)
        leader_state_after = "gone"
        try:
            leader_state_after, _, _ = read_proc_stat(leader_pid)
        except FileNotFoundError:
            leader_state_after = "gone"

        _, doc_reap = run_json([METAFS, "sys", "doctor", "--repair", "--json"], cwd=repo, env=env)
        state_ok = (leader_state_after == "Z") if mode == "no_init" else (leader_state_after == "gone")
        RESULTS["sigkill_pgid_survival_and_proc_stat"] = {
            "pass": (
                diff_ms <= 20
                and state_ok
                and doc_alive["data"]["zombie_slots_found"] == 0
                and rm_alive["error"]["code"] == "ACTIVE_LEASE"
                and doc_reap["data"]["zombie_slots_reclaimed"] == 1
                and doc_reap["data"]["healthy"] is True
            ),
            "recorded_pgid_start": srow[2],
            "expected_pgid_start": expected_pgid_start_ms,
            "diff_ms": diff_ms,
            "leader_pid": leader_pid,
            "leader_state_after": leader_state_after,
            "alive_zombie_found": doc_alive["data"]["zombie_slots_found"],
            "repaired_zombies": doc_reap["data"]["zombie_slots_reclaimed"],
            "repaired_healthy": doc_reap["data"]["healthy"],
            "doctor_issues": doc_reap["data"]["issues"],
        }

        # 10. doctor_orphan_and_single_gc (with --purge-warm-cache, O(1) rm -> 0 refs before sys gc)
        ws_root = init_j["data"]["ws_root_path"]
        os.makedirs(os.path.join(ws_root, ".work.tmp.orphan-check"))
        run_json([METAFS, "unpin", "linux-save", "--json"], cwd=repo, env=env)
        _, rm1 = run_json([METAFS, "rm", "ws1", "--discard-unexported", "--json"], cwd=repo, env=env)
        _, rm2 = run_json([METAFS, "rm", "ws2", "--discard-unexported", "--json"], cwd=repo, env=env)
        refs_before_gc = run(["git", "for-each-ref", "refs/metafs"], cwd=repo, env=env, check=True).stdout.strip()
        _, doc_orph = run_json([METAFS, "sys", "doctor", "--repair", "--json"], cwd=repo, env=env)
        _, gc_j = run_json(
            [METAFS, "sys", "gc", "--purge-warm-cache", "--json"], cwd=repo, env=env
        )
        refs_after = run(["git", "for-each-ref", "refs/metafs"], cwd=repo, env=env, check=True).stdout.strip()
        RESULTS["doctor_orphan_and_single_gc"] = {
            "pass": (
                rm1["data"]["state"] == "absent"
                and rm2["data"]["state"] == "absent"
                and refs_before_gc == ""
                and doc_orph["data"]["orphan_temp_dirs_removed"] == 1
                and gc_j["data"]["purge_warm_cache"] is True
                and isinstance(gc_j["data"].get("warm_caches_purged"), int)
                and refs_after == ""
            ),
            "orphan_temp_dirs_removed": doc_orph["data"]["orphan_temp_dirs_removed"],
            "rm1_refs_deleted": rm1["data"]["refs_deleted_count"],
            "rm2_refs_deleted": rm2["data"]["refs_deleted_count"],
            "refs_before_gc": refs_before_gc,
            "gc": gc_j["data"],
            "refs_after": refs_after,
        }

        print(json.dumps(RESULTS, indent=2))
        all_pass = all(v["pass"] for k, v in RESULTS.items() if k != "env")
        sys.exit(0 if all_pass else 1)
    finally:
        shutil.rmtree(base, ignore_errors=True)


if __name__ == "__main__":
    main()
"""


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def find_docker(explicit):
    if explicit:
        return explicit
    env_docker = os.environ.get("DOCKER_BIN")
    if env_docker:
        return env_docker
    found = shutil.which("docker")
    if found:
        return found
    raise FileNotFoundError("docker CLI not found; set DOCKER_BIN or install docker")


def run_docker_mode(docker_bin, image, stage_dir, script_path, mode):
    cmd = [docker_bin, "run", "--rm"]
    if mode == "init":
        cmd.append("--init")
    cmd += [
        "--platform",
        "linux/arm64",
        "-v",
        f"{stage_dir}:/opt/metafs:ro",
        "-v",
        f"{script_path}:/tmp/verify.py:ro",
        image,
        "sh",
        "-c",
        f"apk add --no-cache -q git python3 sqlite && python3 -B /tmp/verify.py {mode}",
    ]
    p = subprocess.run(cmd, text=True, capture_output=True)
    if not p.stdout.strip():
        raise RuntimeError(f"Docker {mode} produced no stdout (rc={p.returncode})\nstderr={p.stderr}")
    data = json.loads(p.stdout)
    passed = p.returncode == 0 and all(v["pass"] for k, v in data.items() if k != "env")
    return {"passed": passed, "rc": p.returncode, "results": data, "stderr_tail": p.stderr.strip()[-500:]}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", dest="bin_path", default=None, help="Path to aarch64-linux-musl metafs binary")
    parser.add_argument("--tarball", default=DEFAULT_TARBALL, help="Release tarball to extract if --bin omitted")
    parser.add_argument("--docker", default=None, help="Path to docker binary")
    parser.add_argument("--image", default=DEFAULT_IMAGE, help="Linux container image")
    parser.add_argument("--output", default=DEFAULT_OUTPUT, help="Output JSON report path")
    args = parser.parse_args()

    repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
    docker_bin = find_docker(args.docker)
    head_sha = subprocess.check_output(["git", "-C", repo_root, "rev-parse", "HEAD"], text=True).strip()

    with tempfile.TemporaryDirectory(prefix="metafs_linux_e2e_") as tmp_dir:
        bin_dir = os.path.join(tmp_dir, "bin")
        os.makedirs(bin_dir)
        dst_bin = os.path.join(bin_dir, "metafs")
        source_desc = {}
        if args.bin_path:
            shutil.copy2(args.bin_path, dst_bin)
            source_desc = {"type": "binary", "path": args.bin_path, "size_bytes": os.path.getsize(dst_bin), "sha256": sha256_file(dst_bin)}
        else:
            tar_path = args.tarball if os.path.isabs(args.tarball) else os.path.join(repo_root, args.tarball)
            with tarfile.open(tar_path, "r:gz") as tf:
                member = next(m for m in tf.getmembers() if m.name.endswith("/metafs"))
                with tf.extractfile(member) as src, open(dst_bin, "wb") as out:
                    shutil.copyfileobj(src, out)
            source_desc = {
                "type": "tarball",
                "path": os.path.relpath(tar_path, repo_root),
                "tarball_size_bytes": os.path.getsize(tar_path),
                "tarball_sha256": sha256_file(tar_path),
                "binary_size_bytes": os.path.getsize(dst_bin),
                "binary_sha256": sha256_file(dst_bin),
            }
        os.chmod(dst_bin, 0o755)

        script_path = os.path.join(tmp_dir, "verify.py")
        with open(script_path, "w") as f:
            f.write(textwrap.dedent(INNER_SCRIPT))

        runs = {}
        for mode in ("init", "no_init"):
            runs[mode] = run_docker_mode(docker_bin, args.image, tmp_dir, script_path, mode)

    all_passed = all(r["passed"] for r in runs.values())
    report = {
        "metafs_git_head": head_sha,
        "docker_image": args.image,
        "binary_source": source_desc,
        "all_passed": all_passed,
        "runs": runs,
    }
    out_path = args.output if os.path.isabs(args.output) else os.path.join(repo_root, args.output)
    with open(out_path, "w") as f:
        json.dump(report, f, indent=2)
        f.write("\n")

    for mode, r in runs.items():
        checks = {k: v["pass"] for k, v in r["results"].items() if k != "env"}
        print(f"[{mode}] passed={r['passed']} checks={sum(checks.values())}/{len(checks)}")
        for k, ok in checks.items():
            if not ok:
                print(f"  FAIL: {k} -> {r['results'][k]}")
    sys.exit(0 if all_passed else 1)


if __name__ == "__main__":
    main()
