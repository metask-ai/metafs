#!/usr/bin/env python3
"""Track 3 concurrency & GC stress test for MetaFS O(1) hidden Git ref convergence.

Spawns concurrent workspace nodes performing linear checkpoints, randomized rollback
divergences (triggering on-demand `pin-<seq>` creation), `fork --at` children, and
`rm --force` on half the nodes WHILE a background thread continuously runs
`git pack-refs --all && git gc` on the host repo (pass `--prune-now-concurrent`
to switch the background loop to `git gc --prune=now`). Also verifies a
50-linear-checkpoint control node stays at <= 2 refs, `git fsck --strict --full`
exits 0 with zero lost objects, surviving nodes & forks read back exact contents,
final cleanup leaves 0 `refs/metafs` refs, and host HEAD/status stay untouched.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import random
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path


def run_cmd(argv: list[str], cwd: Path, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        cwd=str(cwd),
        env=env,
        text=True,
        capture_output=True,
        check=False,
    )


def run_metafs(
    bin_path: Path,
    args: list[str],
    cwd: Path,
    env: dict[str, str],
) -> tuple[subprocess.CompletedProcess[str], dict]:
    proc = run_cmd([str(bin_path), *args, "--json"], cwd, env)
    combined = (proc.stdout + "\n" + proc.stderr).lower()
    if "sqlite_busy" in combined:
        raise RuntimeError(f"SQLITE_BUSY detected in {' '.join(args)}: {proc.stdout} {proc.stderr}")
    if "cannot lock ref" in combined or "unable to create" in combined and ".lock" in combined:
        raise RuntimeError(f"ref lock failure detected in {' '.join(args)}: {proc.stdout} {proc.stderr}")
    payload: dict = {}
    if proc.stdout.strip():
        try:
            payload = json.loads(proc.stdout)
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"Invalid JSON from {' '.join(args)} (rc={proc.returncode}): {proc.stdout} {proc.stderr}") from exc
    return proc, payload


def list_refs(repo_dir: Path, prefix: str, env: dict[str, str]) -> list[str]:
    proc = run_cmd(["git", "for-each-ref", "--format=%(refname)", prefix], repo_dir, env)
    if proc.returncode != 0:
        raise RuntimeError(f"git for-each-ref failed: {proc.stderr}")
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def main() -> int:
    parser = argparse.ArgumentParser(description="MetaFS Track 3 ref convergence stress test")
    parser.add_argument("--bin", default="zig-out/bin/metafs", help="Path to metafs binary")
    parser.add_argument("--nodes", type=int, default=20, help="Concurrent workspace node count")
    parser.add_argument("--checkpoints", type=int, default=20, help="Checkpoints per concurrent node")
    parser.add_argument("--seed", type=int, default=20261226, help="PRNG seed for rollback divergence")
    parser.add_argument(
        "--prune-now-concurrent",
        action="store_true",
        help="Pass --prune=now to background git gc during active writes (unsafe in Git itself; exposes Git's loose-object prune race)",
    )
    args = parser.parse_args()

    bin_path = Path(args.bin).resolve()
    if not bin_path.is_file():
        print(f"error: binary not found: {bin_path}", file=sys.stderr)
        return 2

    tmp_root = Path(tempfile.mkdtemp(prefix="metafs-t3-stress-"))
    try:
        repo_dir = tmp_root / "repo"
        home_dir = tmp_root / "metafs_home"
        repo_dir.mkdir(parents=True)
        home_dir.mkdir(parents=True)

        env = os.environ.copy()
        env["METAFS_HOME"] = str(home_dir)
        env["HOME"] = str(home_dir)
        env["GIT_AUTHOR_NAME"] = "Stress"
        env["GIT_AUTHOR_EMAIL"] = "stress@localhost"
        env["GIT_COMMITTER_NAME"] = "Stress"
        env["GIT_COMMITTER_EMAIL"] = "stress@localhost"

        for git_cmd in [
            ["git", "init", "-b", "main"],
            ["git", "config", "user.name", "Stress"],
            ["git", "config", "user.email", "stress@localhost"],
        ]:
            res = run_cmd(git_cmd, repo_dir, env)
            if res.returncode != 0:
                raise RuntimeError(f"{git_cmd} failed: {res.stderr}")

        (repo_dir / "src.txt").write_text("base\n", encoding="utf-8")
        (repo_dir / "state.txt").write_text("v0\n", encoding="utf-8")
        for git_cmd in [
            ["git", "add", "src.txt", "state.txt"],
            ["git", "commit", "-m", "init"],
        ]:
            res = run_cmd(git_cmd, repo_dir, env)
            if res.returncode != 0:
                raise RuntimeError(f"{git_cmd} failed: {res.stderr}")

        head_before = run_cmd(["git", "rev-parse", "HEAD"], repo_dir, env).stdout.strip()
        status_before = run_cmd(["git", "status", "--porcelain"], repo_dir, env).stdout

        proc, _ = run_metafs(bin_path, ["init"], repo_dir, env)
        if proc.returncode != 0:
            raise RuntimeError(f"metafs init failed: {proc.stdout} {proc.stderr}")

        # Control node: 50 linear checkpoints -> MUST stay <= 2 refs (`base` + `head`).
        ctrl_proc, ctrl_data = run_metafs(bin_path, ["create", "ctrl-50"], repo_dir, env)
        if ctrl_proc.returncode != 0:
            raise RuntimeError(f"create ctrl-50 failed: {ctrl_proc.stdout} {ctrl_proc.stderr}")
        ctrl_id = ctrl_data["data"]["node_id"]
        ctrl_work = Path(ctrl_data["data"]["work_path"])
        for seq in range(1, 51):
            (ctrl_work / "state.txt").write_text(f"ctrl-{seq}\n", encoding="utf-8")
            cp, _ = run_metafs(bin_path, ["checkpoint", "ctrl-50", "-m", f"ctrl-{seq}"], repo_dir, env)
            if cp.returncode != 0:
                raise RuntimeError(f"ctrl-50 checkpoint {seq} failed: {cp.stdout} {cp.stderr}")
        ctrl_refs = list_refs(repo_dir, f"refs/metafs/nodes/{ctrl_id}", env)
        expected_ctrl_refs = {
            f"refs/metafs/nodes/{ctrl_id}/base",
            f"refs/metafs/nodes/{ctrl_id}/head",
        }
        if set(ctrl_refs) != expected_ctrl_refs:
            raise RuntimeError(f"Expected exact refs {sorted(expected_ctrl_refs)} for ctrl-50, got {sorted(ctrl_refs)}")

        stop_gc = threading.Event()
        gc_runs = 0
        gc_errors: list[str] = []

        gc_cmd = ["git", "gc", "--prune=now"] if args.prune_now_concurrent else ["git", "gc"]

        def host_gc_loop() -> None:
            nonlocal gc_runs
            while not stop_gc.is_set():
                p1 = run_cmd(["git", "pack-refs", "--all"], repo_dir, env)
                if p1.returncode != 0:
                    gc_errors.append(f"pack-refs failed: {p1.stderr.strip()}")
                p2 = run_cmd(gc_cmd, repo_dir, env)
                if p2.returncode != 0:
                    gc_errors.append(f"git gc failed: {p2.stderr.strip()}")
                gc_runs += 1
                time.sleep(0.05)

        t0 = time.monotonic()
        gc_thread = threading.Thread(target=host_gc_loop, daemon=True)
        gc_thread.start()

        created_nodes: list[str] = ["ctrl-50"]
        created_lock = threading.Lock()
        expected_contents: dict[str, tuple[Path, str]] = {"ctrl-50": (ctrl_work, "ctrl-50\n")}

        def worker(idx: int) -> dict:
            rng = random.Random(args.seed + idx)
            ws_name = f"ws-{idx:02d}"
            p, data = run_metafs(bin_path, ["create", ws_name], repo_dir, env)
            if p.returncode != 0:
                raise RuntimeError(f"create {ws_name} failed: {p.stdout} {p.stderr}")
            node_id = data["data"]["node_id"]
            work = Path(data["data"]["work_path"])
            history: dict[int, str] = {0: "v0\n"}
            fork_checks: list[tuple[str, Path, str]] = []
            divergences = 0

            for step in range(1, args.checkpoints + 1):
                if step >= 4 and rng.random() < 0.25:
                    target_seq = rng.randint(1, step - 2)
                    rb_p, _ = run_metafs(bin_path, ["rollback", ws_name, "--to", f"ckpt-{target_seq}"], repo_dir, env)
                    if rb_p.returncode != 0:
                        raise RuntimeError(f"rollback {ws_name} to ckpt-{target_seq} failed: {rb_p.stdout} {rb_p.stderr}")
                    divergences += 1
                content = f"node-{idx:02d}-step-{step:02d}\n"
                (work / "state.txt").write_text(content, encoding="utf-8")
                cp_p, cp_d = run_metafs(bin_path, ["checkpoint", ws_name, "-m", f"s{step}"], repo_dir, env)
                if cp_p.returncode != 0:
                    raise RuntimeError(f"checkpoint {ws_name} step {step} failed: {cp_p.stdout} {cp_p.stderr}")
                seq = int(cp_d["data"]["seq"])
                history[seq] = content
                if step == args.checkpoints // 2:
                    pick_seq = rng.choice(sorted(k for k in history if k > 0))
                    fork_name = f"fork-{idx:02d}"
                    fp, fd = run_metafs(bin_path, ["fork", ws_name, fork_name, "--at", f"ckpt-{pick_seq}"], repo_dir, env)
                    if fp.returncode != 0:
                        raise RuntimeError(f"fork {fork_name} from {ws_name}@ckpt-{pick_seq} failed: {fp.stdout} {fp.stderr}")
                    fork_work = Path(fd["data"]["work_path"])
                    fork_checks.append((fork_name, fork_work, history[pick_seq]))

            removed_self = idx % 2 == 0
            if removed_self:
                rm_p, _ = run_metafs(bin_path, ["rm", ws_name, "--force"], repo_dir, env)
                if rm_p.returncode != 0:
                    raise RuntimeError(f"rm --force {ws_name} failed: {rm_p.stdout} {rm_p.stderr}")

            with created_lock:
                if not removed_self:
                    created_nodes.append(ws_name)
                    last_seq = max(history)
                    expected_contents[ws_name] = (work, history[last_seq])
                for fn, fw, exp in fork_checks:
                    created_nodes.append(fn)
                    expected_contents[fn] = (fw, exp)

            return {"ws": ws_name, "node_id": node_id, "divergences": divergences, "removed": removed_self, "forks": len(fork_checks)}

        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=args.nodes) as pool:
                futures = [pool.submit(worker, i) for i in range(args.nodes)]
                results = [f.result() for f in futures]
        finally:
            stop_gc.set()
            gc_thread.join(timeout=30)

        elapsed = time.monotonic() - t0
        if gc_errors:
            raise RuntimeError(f"Background host gc errors: {gc_errors[:5]}")

        # Aggressive quiescent prune + strict fsck verifies zero lost objects across all surviving nodes & forks.
        for gcmd in (["git", "pack-refs", "--all"], ["git", "gc", "--prune=now"]):
            gres = run_cmd(gcmd, repo_dir, env)
            if gres.returncode != 0:
                raise RuntimeError(f"quiescent {' '.join(gcmd)} failed: {gres.stderr}")

        # Verify surviving nodes & fork --at children read back exact contents.
        for name, (wpath, expected) in expected_contents.items():
            got = (wpath / "state.txt").read_text(encoding="utf-8")
            if got != expected:
                raise RuntimeError(f"Content mismatch on {name}: expected {expected!r}, got {got!r}")

        # Verify host git fsck --strict --full exits 0 and host HEAD/status untouched.
        fsck = run_cmd(["git", "fsck", "--strict", "--full"], repo_dir, env)
        if fsck.returncode != 0:
            raise RuntimeError(f"git fsck failed (rc={fsck.returncode}): {fsck.stdout}\n{fsck.stderr}")

        db_path = next(home_dir.rglob("state.db"))
        con = sqlite3.connect(str(db_path))
        non_committed_gc = con.execute(
            "SELECT COUNT(*) FROM op_journal WHERE op_type = 'gc' AND status != 'committed'"
        ).fetchone()[0]
        live_ckpt_shas = [
            row[0]
            for row in con.execute(
                """
                SELECT DISTINCT c.git_commit_sha
                FROM checkpoints c
                JOIN clone_nodes n ON n.node_id = c.node_id
                WHERE n.state != 'pruned'
                UNION
                SELECT DISTINCT c.git_commit_sha
                FROM clone_nodes n
                JOIN checkpoints c ON c.checkpoint_id = n.origin_checkpoint_id
                WHERE n.state != 'pruned' AND n.origin_checkpoint_id IS NOT NULL
                """
            ).fetchall()
            if row[0]
        ]
        con.close()
        if non_committed_gc != 0:
            raise RuntimeError(f"Expected 0 non-committed gc ops after stress run, got {non_committed_gc}")
        if not live_ckpt_shas:
            raise RuntimeError("Expected at least one live checkpoint SHA in state.db")
        for sha in live_ckpt_shas:
            chk = run_cmd(["git", "cat-file", "-e", sha], repo_dir, env)
            if chk.returncode != 0:
                raise RuntimeError(f"Live checkpoint commit {sha} missing after git gc --prune=now: {chk.stderr}")

        for r in results:
            if r["removed"]:
                continue
            nid = r["node_id"]
            nrefs = list_refs(repo_dir, f"refs/metafs/nodes/{nid}", env)
            req_refs = {f"refs/metafs/nodes/{nid}/base", f"refs/metafs/nodes/{nid}/head"}
            if not req_refs.issubset(set(nrefs)):
                raise RuntimeError(f"Surviving node {r['ws']} ({nid}) missing base/head refs: {nrefs}")
            max_allowed = 2 + r["divergences"]
            if not (2 <= len(nrefs) <= max_allowed):
                raise RuntimeError(f"Surviving node {r['ws']} ({nid}) ref count {len(nrefs)} outside [2, {max_allowed}]: {nrefs}")

        head_after = run_cmd(["git", "rev-parse", "HEAD"], repo_dir, env).stdout.strip()
        status_after = run_cmd(["git", "status", "--porcelain"], repo_dir, env).stdout
        if head_after != head_before:
            raise RuntimeError(f"Host HEAD mutated: before={head_before}, after={head_after}")
        if status_after != status_before:
            raise RuntimeError(f"Host status mutated: before={status_before!r}, after={status_after!r}")

        refs_peak_after_run = len(list_refs(repo_dir, "refs/metafs", env))

        # Remove all remaining nodes and purge tombstones in one pass -> 0 refs.
        for name in list(created_nodes):
            rm_p, _ = run_metafs(bin_path, ["rm", name, "--force"], repo_dir, env)
            if rm_p.returncode != 0:
                raise RuntimeError(f"final rm {name} failed: {rm_p.stdout} {rm_p.stderr}")
        gc_p, gc_d = run_metafs(bin_path, ["gc", "--purge-tombstones"], repo_dir, env)
        if gc_p.returncode != 0:
            raise RuntimeError(f"final gc --purge-tombstones failed: {gc_p.stdout} {gc_p.stderr}")

        refs_final = list_refs(repo_dir, "refs/metafs", env)
        if refs_final:
            raise RuntimeError(f"Expected 0 refs/metafs after final cleanup, got {len(refs_final)}: {refs_final[:10]}")

        for gcmd in (["git", "pack-refs", "--all"], ["git", "gc", "--prune=now"], ["git", "fsck", "--strict", "--full"]):
            gres = run_cmd(gcmd, repo_dir, env)
            if gres.returncode != 0:
                raise RuntimeError(f"post-cleanup {' '.join(gcmd)} failed: {gres.stdout}\n{gres.stderr}")

        total_divergences = sum(r["divergences"] for r in results)
        total_forks = sum(r["forks"] for r in results)
        print(json.dumps({
            "ok": True,
            "nodes": args.nodes,
            "checkpoints_per_node": args.checkpoints,
            "ctrl_50_refs": len(ctrl_refs),
            "verified_live_checkpoints": len(live_ckpt_shas),
            "total_divergences": total_divergences,
            "total_forks": total_forks,
            "host_gc_runs": gc_runs,
            "prune_now_concurrent": args.prune_now_concurrent,
            "non_committed_gc_ops": non_committed_gc,
            "refs_after_stress": refs_peak_after_run,
            "refs_after_cleanup": len(refs_final),
            "tombstones_purged": gc_d.get("data", {}).get("tombstones_purged", 0),
            "elapsed_sec": round(elapsed, 2),
        }, indent=2))
        return 0
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
