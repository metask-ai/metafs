#!/usr/bin/env python3
"""Track 3 concurrency & GC stress test for MetaFS v2 O(1) hidden Git ref convergence.

Spawns concurrent workspace nodes performing linear `snap`s, randomized internal
`restore --discard-changes` divergences (triggering `branch/<seq>` creation),
`create --from <ws>@ckpt-N` children, `pin`/`unpin` retention across `rm`,
concurrent external `restore` A -> B (`cursor-next` 6-step staging protocol),
and O(1) `rm --discard-unexported` on half the nodes WHILE a background thread
continuously runs `git pack-refs --all && git gc` on the host repo (pass
`--prune-now-concurrent` to switch the background loop to `git gc --prune=now`).

Also verifies:
- `ctrl-50` (50 linear snaps) stays at exact `{base, head}` refs (zero stray refs).
- Zero stray `cursor-next` refs after quiet completion.
- `PRAGMA user_version == 5` and zero legacy v1 tables (`clone_nodes`, `checkpoints`, `node_git_refs`).
- `sys doctor --rebuild-cache` rebuilds `snapshot_cache` cleanly from Git SoT.
- `git fsck --strict --full` exits 0 with zero lost objects.
- Surviving nodes, forks, external-restore targets, and pins read back exact contents.
- Final cleanup leaves 0 `refs/metafs` refs immediately after `rm`/`unpin` (before `sys gc`).
- Host HEAD and `git status --porcelain` stay untouched.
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
    if "cannot lock ref" in combined or ("unable to create" in combined and ".lock" in combined):
        raise RuntimeError(f"ref lock failure detected in {' '.join(args)}: {proc.stdout} {proc.stderr}")
    payload: dict = {}
    if proc.stdout.strip():
        try:
            payload = json.loads(proc.stdout)
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"Invalid JSON from {' '.join(args)} (rc={proc.returncode}): {proc.stdout} {proc.stderr}") from exc
        if payload.get("schema_version") != 2:
            raise RuntimeError(f"Expected schema_version=2 from {' '.join(args)}, got {payload.get('schema_version')!r}: {payload}")
    return proc, payload


def list_refs(repo_dir: Path, prefix: str, env: dict[str, str]) -> list[str]:
    proc = run_cmd(["git", "for-each-ref", "--format=%(refname)", prefix], repo_dir, env)
    if proc.returncode != 0:
        raise RuntimeError(f"git for-each-ref failed: {proc.stderr}")
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def main() -> int:
    parser = argparse.ArgumentParser(description="MetaFS v2 Track 3 ref convergence stress test")
    parser.add_argument("--bin", default="zig-out/bin/metafs", help="Path to metafs binary")
    parser.add_argument("--nodes", type=int, default=20, help="Concurrent workspace node count")
    parser.add_argument("--checkpoints", type=int, default=20, help="Snaps per concurrent node")
    parser.add_argument("--ext-workers", type=int, default=4, help="Concurrent external-restore A->B workers")
    parser.add_argument("--seed", type=int, default=20261226, help="PRNG seed for restore divergence")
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

        orig_shim_dir = os.environ.get("METAFS_GIT_SHIM_DIR", "")
        orig_real_git = os.environ.get("METAFS_GIT_SHIM_REAL_GIT", "")
        env = {k: v for k, v in os.environ.items() if not k.startswith("METAFS_")}
        raw_path = env.get("PATH", "")
        if raw_path:
            parts = [
                p
                for p in raw_path.split(os.pathsep)
                if p and p != orig_shim_dir and f"{os.sep}shims{os.sep}readonly" not in p
            ]
            if orig_real_git:
                rg_dir = str(Path(orig_real_git).parent)
                if rg_dir not in parts:
                    parts.append(rg_dir)
            env["PATH"] = os.pathsep.join(parts)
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

        proc, _ = run_metafs(bin_path, ["sys", "init"], repo_dir, env)
        if proc.returncode != 0:
            raise RuntimeError(f"metafs sys init failed: {proc.stdout} {proc.stderr}")

        # Control node: 50 linear snaps -> MUST stay exact `{base, head}`.
        ctrl_proc, ctrl_data = run_metafs(bin_path, ["create", "ctrl-50"], repo_dir, env)
        if ctrl_proc.returncode != 0:
            raise RuntimeError(f"create ctrl-50 failed: {ctrl_proc.stdout} {ctrl_proc.stderr}")
        ctrl_id = ctrl_data["data"]["node_id"]
        ctrl_work = Path(ctrl_data["data"]["work_path"])
        for seq in range(1, 51):
            (ctrl_work / "state.txt").write_text(f"ctrl-{seq}\n", encoding="utf-8")
            cp, _ = run_metafs(bin_path, ["snap", "ctrl-50", "-m", f"ctrl-{seq}"], repo_dir, env)
            if cp.returncode != 0:
                raise RuntimeError(f"ctrl-50 snap {seq} failed: {cp.stdout} {cp.stderr}")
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
        created_pins: dict[str, str] = {}
        created_lock = threading.Lock()
        expected_contents: dict[str, tuple[Path, str]] = {"ctrl-50": (ctrl_work, "ctrl-50\n")}
        ext_cursor_checks: list[tuple[str, str, str]] = []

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
            pin_checks: list[tuple[str, str]] = []
            divergences = 0

            for step in range(1, args.checkpoints + 1):
                if step >= 4 and rng.random() < 0.25:
                    target_seq = rng.randint(1, step - 2)
                    rb_p, _ = run_metafs(
                        bin_path,
                        ["restore", ws_name, f"{ws_name}@ckpt-{target_seq}", "--discard-changes"],
                        repo_dir,
                        env,
                    )
                    if rb_p.returncode != 0:
                        raise RuntimeError(f"restore {ws_name} to ckpt-{target_seq} failed: {rb_p.stdout} {rb_p.stderr}")
                    divergences += 1
                content = f"node-{idx:02d}-step-{step:02d}\n"
                (work / "state.txt").write_text(content, encoding="utf-8")
                cp_p, cp_d = run_metafs(bin_path, ["snap", ws_name, "-m", f"s{step}"], repo_dir, env)
                if cp_p.returncode != 0:
                    raise RuntimeError(f"snap {ws_name} step {step} failed: {cp_p.stdout} {cp_p.stderr}")
                seq = int(cp_d["data"]["seq"])
                history[seq] = content
                if step == args.checkpoints // 2:
                    pick_seq = rng.choice(sorted(k for k in history if k > 0))
                    fork_name = f"fork-{idx:02d}"
                    fp, fd = run_metafs(
                        bin_path,
                        ["create", fork_name, "--from", f"{ws_name}@ckpt-{pick_seq}"],
                        repo_dir,
                        env,
                    )
                    if fp.returncode != 0:
                        raise RuntimeError(f"create {fork_name} --from {ws_name}@ckpt-{pick_seq} failed: {fp.stdout} {fp.stderr}")
                    fork_work = Path(fd["data"]["work_path"])
                    fork_checks.append((fork_name, fork_work, history[pick_seq]))

                    pin_name = f"stress-pin-{idx:02d}"
                    pp, pd = run_metafs(
                        bin_path,
                        ["pin", f"{ws_name}@ckpt-{pick_seq}", pin_name],
                        repo_dir,
                        env,
                    )
                    if pp.returncode != 0:
                        raise RuntimeError(f"pin {ws_name}@ckpt-{pick_seq} {pin_name} failed: {pp.stdout} {pp.stderr}")
                    if pd.get("op_id") is not None:
                        raise RuntimeError(f"Expected op_id=null for pin {pin_name}, got {pd.get('op_id')!r}")
                    pin_checks.append((pin_name, history[pick_seq]))

            removed_self = idx % 2 == 0
            if removed_self:
                rm_p, rm_d = run_metafs(bin_path, ["rm", ws_name, "--discard-unexported"], repo_dir, env)
                if rm_p.returncode != 0:
                    raise RuntimeError(f"rm --discard-unexported {ws_name} failed: {rm_p.stdout} {rm_p.stderr}")
                if rm_d.get("data", {}).get("state") != "absent":
                    raise RuntimeError(f"Expected state=absent after rm {ws_name}, got {rm_d}")
                leftover = list_refs(repo_dir, f"refs/metafs/nodes/{node_id}", env)
                if leftover:
                    raise RuntimeError(f"Expected immediate 0 refs after O(1) rm {ws_name}, got {leftover}")

            with created_lock:
                if not removed_self:
                    created_nodes.append(ws_name)
                    last_seq = max(history)
                    expected_contents[ws_name] = (work, history[last_seq])
                for fn, fw, exp in fork_checks:
                    created_nodes.append(fn)
                    expected_contents[fn] = (fw, exp)
                for pn, exp in pin_checks:
                    created_pins[pn] = exp

            return {
                "ws": ws_name,
                "node_id": node_id,
                "divergences": divergences,
                "removed": removed_self,
                "forks": len(fork_checks),
                "pins": len(pin_checks),
            }

        def ext_restore_worker(j: int) -> dict:
            """Exercises external `restore` A -> B (`cursor-next`) under concurrent GC + donor `rm` + `unpin`."""
            src_a = f"ext-a-{j:02d}"
            src_b = f"ext-b-{j:02d}"
            tgt = f"ext-tgt-{j:02d}"
            pin_a = f"ext-pin-a-{j:02d}"
            pin_b = f"ext-pin-b-{j:02d}"

            pa, da = run_metafs(bin_path, ["create", src_a], repo_dir, env)
            if pa.returncode != 0:
                raise RuntimeError(f"create {src_a} failed: {pa.stdout} {pa.stderr}")
            src_a_id = da["data"]["node_id"]
            (Path(da["data"]["work_path"]) / "state.txt").write_text(f"ext-A-{j:02d}\n", encoding="utf-8")
            spa, spa_d = run_metafs(bin_path, ["snap", src_a, "-m", "ext-A"], repo_dir, env)
            if spa.returncode != 0:
                raise RuntimeError(f"snap {src_a} failed: {spa.stdout} {spa.stderr}")
            pina, _ = run_metafs(bin_path, ["pin", f"{src_a}@ckpt-{spa_d['data']['seq']}", pin_a], repo_dir, env)
            if pina.returncode != 0:
                raise RuntimeError(f"pin {pin_a} failed: {pina.stdout} {pina.stderr}")

            pb, db = run_metafs(bin_path, ["create", src_b], repo_dir, env)
            if pb.returncode != 0:
                raise RuntimeError(f"create {src_b} failed: {pb.stdout} {pb.stderr}")
            src_b_id = db["data"]["node_id"]
            (Path(db["data"]["work_path"]) / "state.txt").write_text(f"ext-B-{j:02d}\n", encoding="utf-8")
            spb, spb_d = run_metafs(bin_path, ["snap", src_b, "-m", "ext-B"], repo_dir, env)
            if spb.returncode != 0:
                raise RuntimeError(f"snap {src_b} failed: {spb.stdout} {spb.stderr}")
            sha_b = spb_d["data"]["git_commit_sha"]
            pinb, _ = run_metafs(bin_path, ["pin", f"{src_b}@ckpt-{spb_d['data']['seq']}", pin_b], repo_dir, env)
            if pinb.returncode != 0:
                raise RuntimeError(f"pin {pin_b} failed: {pinb.stdout} {pinb.stderr}")

            pt, dt = run_metafs(bin_path, ["create", tgt], repo_dir, env)
            if pt.returncode != 0:
                raise RuntimeError(f"create {tgt} failed: {pt.stdout} {pt.stderr}")
            tgt_id = dt["data"]["node_id"]
            tgt_work = Path(dt["data"]["work_path"])
            (tgt_work / "state.txt").write_text(f"ext-init-{j:02d}\n", encoding="utf-8")
            spt, _ = run_metafs(bin_path, ["snap", tgt, "-m", "ext-init"], repo_dir, env)
            if spt.returncode != 0:
                raise RuntimeError(f"snap {tgt} failed: {spt.stdout} {spt.stderr}")

            swaps = 0
            for _ in range(3):
                for pin_name, exp_txt in ((pin_a, f"ext-A-{j:02d}\n"), (pin_b, f"ext-B-{j:02d}\n")):
                    rp, rd = run_metafs(
                        bin_path,
                        ["restore", tgt, f"pin:{pin_name}", "--discard-changes"],
                        repo_dir,
                        env,
                    )
                    if rp.returncode != 0:
                        raise RuntimeError(f"ext restore {tgt} -> pin:{pin_name} failed: {rp.stdout} {rp.stderr}")
                    if rd["data"].get("external_snapshot") is not True:
                        raise RuntimeError(f"Expected external_snapshot=true on {tgt} -> pin:{pin_name}, got {rd}")
                    got = (tgt_work / "state.txt").read_text(encoding="utf-8")
                    if got != exp_txt:
                        raise RuntimeError(f"Ext restore content mismatch on {tgt}: expected {exp_txt!r}, got {got!r}")
                    cnext = list_refs(repo_dir, f"refs/metafs/nodes/{tgt_id}/cursor-next", env)
                    if cnext:
                        raise RuntimeError(f"Stray cursor-next after quiet ext restore on {tgt}: {cnext}")
                    swaps += 1

            # Delete both donors AND both pins; ONLY tgt's cursor ref now keeps sha_b alive!
            for dn, did in ((src_a, src_a_id), (src_b, src_b_id)):
                rm_p, _ = run_metafs(bin_path, ["rm", dn, "--discard-unexported"], repo_dir, env)
                if rm_p.returncode != 0:
                    raise RuntimeError(f"rm donor {dn} failed: {rm_p.stdout} {rm_p.stderr}")
                if list_refs(repo_dir, f"refs/metafs/nodes/{did}", env):
                    raise RuntimeError(f"Donor {dn} ({did}) still has refs after rm")
            for pn in (pin_a, pin_b):
                up_p, _ = run_metafs(bin_path, ["unpin", pn], repo_dir, env)
                if up_p.returncode != 0:
                    raise RuntimeError(f"unpin {pn} failed: {up_p.stdout} {up_p.stderr}")

            with created_lock:
                created_nodes.append(tgt)
                expected_contents[tgt] = (tgt_work, f"ext-B-{j:02d}\n")
                ext_cursor_checks.append((tgt, tgt_id, sha_b))

            return {"ext_swaps": swaps}

        try:
            total_workers = args.nodes + args.ext_workers
            with concurrent.futures.ThreadPoolExecutor(max_workers=total_workers) as pool:
                main_futs = [pool.submit(worker, i) for i in range(args.nodes)]
                ext_futs = [pool.submit(ext_restore_worker, j) for j in range(args.ext_workers)]
                results = [f.result() for f in main_futs]
                ext_results = [f.result() for f in ext_futs]
        finally:
            stop_gc.set()
            gc_thread.join(timeout=30)

        elapsed = time.monotonic() - t0
        if gc_errors:
            raise RuntimeError(f"Background host gc errors: {gc_errors[:5]}")

        # Aggressive quiescent prune + strict fsck verifies zero lost objects across all surviving nodes, forks, cursors & pins.
        for gcmd in (["git", "pack-refs", "--all"], ["git", "gc", "--prune=now"]):
            gres = run_cmd(gcmd, repo_dir, env)
            if gres.returncode != 0:
                raise RuntimeError(f"quiescent {' '.join(gcmd)} failed: {gres.stderr}")

        # Verify zero stray `cursor-next` refs anywhere after quiet completion.
        stray_cursor_next = [r for r in list_refs(repo_dir, "refs/metafs", env) if r.endswith("/cursor-next")]
        if stray_cursor_next:
            raise RuntimeError(f"Stray cursor-next refs after quiet completion: {stray_cursor_next}")

        # Verify ctrl-50 STILL has exact `{base, head}`.
        ctrl_refs_after = list_refs(repo_dir, f"refs/metafs/nodes/{ctrl_id}", env)
        if set(ctrl_refs_after) != expected_ctrl_refs:
            raise RuntimeError(f"ctrl-50 refs drifted: expected {sorted(expected_ctrl_refs)}, got {sorted(ctrl_refs_after)}")

        # Verify external-restore targets kept commit B reachable strictly via `cursor`.
        for tgt, tgt_id, sha_b in ext_cursor_checks:
            cursor_val = run_cmd(["git", "rev-parse", f"refs/metafs/nodes/{tgt_id}/cursor"], repo_dir, env)
            if cursor_val.returncode != 0 or cursor_val.stdout.strip() != sha_b:
                raise RuntimeError(f"{tgt} cursor mismatch: expected {sha_b}, got rc={cursor_val.returncode} out={cursor_val.stdout!r}")
            if run_cmd(["git", "cat-file", "-e", sha_b], repo_dir, env).returncode != 0:
                raise RuntimeError(f"External cursor target {sha_b} for {tgt} missing after git gc --prune=now")

        # Verify surviving nodes, forks & ext targets read back exact contents.
        for name, (wpath, expected) in expected_contents.items():
            got = (wpath / "state.txt").read_text(encoding="utf-8")
            if got != expected:
                raise RuntimeError(f"Content mismatch on {name}: expected {expected!r}, got {got!r}")

        # Verify all pins (including from deleted workers!) survive git gc --prune=now with exact content.
        for pin_name, expected in created_pins.items():
            show_p = run_cmd(["git", "show", f"refs/metafs/pins/{pin_name}:state.txt"], repo_dir, env)
            if show_p.returncode != 0 or show_p.stdout != expected:
                raise RuntimeError(f"Pin {pin_name} mismatch/pruned: rc={show_p.returncode} expected={expected!r} got={show_p.stdout!r}")

        # Verify host git fsck --strict --full exits 0.
        fsck = run_cmd(["git", "fsck", "--strict", "--full"], repo_dir, env)
        if fsck.returncode != 0:
            raise RuntimeError(f"git fsck failed (rc={fsck.returncode}): {fsck.stdout}\n{fsck.stderr}")

        # Verify SQLite v2 DDL (`user_version == 5`, zero legacy v1 tables, zero stuck ops).
        db_path = repo_dir / ".metafs" / "state.db"
        con = sqlite3.connect(str(db_path))
        user_ver = con.execute("PRAGMA user_version").fetchone()[0]
        tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
        stuck_ops = con.execute(
            "SELECT COUNT(*) FROM op_journal WHERE status IN ('pending', 'needs_doctor')"
        ).fetchone()[0]
        deleted_rows = con.execute("SELECT COUNT(*) FROM deleted_workspaces").fetchone()[0]
        live_snap_shas = [
            row[0]
            for row in con.execute(
                """
                SELECT DISTINCT sc.git_commit_sha
                FROM snapshot_cache sc
                JOIN workspaces w ON w.node_id = sc.node_id
                """
            ).fetchall()
            if row[0]
        ]
        con.close()
        if user_ver != 5:
            raise RuntimeError(f"Expected PRAGMA user_version=5, got {user_ver}")
        legacy_present = tables & {"clone_nodes", "checkpoints", "node_git_refs"}
        if legacy_present:
            raise RuntimeError(f"Legacy v1 tables present in v2 state.db: {sorted(legacy_present)}")
        if stuck_ops != 0:
            raise RuntimeError(f"Expected 0 pending/needs_doctor ops after stress run, got {stuck_ops}")
        if not live_snap_shas:
            raise RuntimeError("Expected at least one live snapshot SHA in snapshot_cache")
        for sha in live_snap_shas:
            chk = run_cmd(["git", "cat-file", "-e", sha], repo_dir, env)
            if chk.returncode != 0:
                raise RuntimeError(f"Live snapshot commit {sha} missing after git gc --prune=now: {chk.stderr}")

        # Verify `sys doctor --rebuild-cache` rebuilds cleanly from Git SoT.
        doc_p, doc_d = run_metafs(bin_path, ["sys", "doctor", "--rebuild-cache"], repo_dir, env)
        if doc_p.returncode != 0:
            raise RuntimeError(f"sys doctor --rebuild-cache failed: {doc_p.stdout} {doc_p.stderr}")
        doc_data = doc_d.get("data", {})
        if not doc_data.get("healthy"):
            raise RuntimeError(f"Expected healthy=true after rebuild-cache, got {doc_data}")
        if doc_data.get("cache_trailer_mismatches") or doc_data.get("duplicate_seq_conflicts"):
            raise RuntimeError(f"Cache rebuild reported conflicts: {doc_data}")
        if doc_data.get("cursor_next_reclaimed", 0) != 0:
            raise RuntimeError(f"Expected 0 cursor_next_reclaimed after quiet run, got {doc_data}")

        # Verify surviving main workers have `{base, head}`, no `cursor-next`, and bounded ref count.
        for r in results:
            if r["removed"]:
                continue
            nid = r["node_id"]
            nrefs = list_refs(repo_dir, f"refs/metafs/nodes/{nid}", env)
            req_refs = {f"refs/metafs/nodes/{nid}/base", f"refs/metafs/nodes/{nid}/head"}
            if not req_refs.issubset(set(nrefs)):
                raise RuntimeError(f"Surviving node {r['ws']} ({nid}) missing base/head refs: {nrefs}")
            if any(ref.endswith("/cursor-next") for ref in nrefs):
                raise RuntimeError(f"Surviving node {r['ws']} ({nid}) has stray cursor-next: {nrefs}")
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

        # Full cleanup: unpin all stress pins + O(1) rm all surviving nodes -> 0 refs BEFORE `sys gc`.
        for pin_name in sorted(created_pins):
            up_p, _ = run_metafs(bin_path, ["unpin", pin_name], repo_dir, env)
            if up_p.returncode != 0:
                raise RuntimeError(f"final unpin {pin_name} failed: {up_p.stdout} {up_p.stderr}")
        for name in list(created_nodes):
            rm_p, rm_d = run_metafs(bin_path, ["rm", name, "--discard-unexported"], repo_dir, env)
            if rm_p.returncode != 0:
                raise RuntimeError(f"final rm {name} failed: {rm_p.stdout} {rm_p.stderr}")
            if rm_d.get("data", {}).get("state") != "absent":
                raise RuntimeError(f"Expected state=absent on final rm {name}, got {rm_d}")

        refs_before_gc = list_refs(repo_dir, "refs/metafs", env)
        if refs_before_gc:
            raise RuntimeError(f"Expected 0 refs/metafs immediately after rm/unpin (before sys gc), got {len(refs_before_gc)}: {refs_before_gc[:10]}")

        gc_p, gc_d = run_metafs(bin_path, ["sys", "gc"], repo_dir, env)
        if gc_p.returncode != 0:
            raise RuntimeError(f"final sys gc failed: {gc_p.stdout} {gc_p.stderr}")

        refs_final = list_refs(repo_dir, "refs/metafs", env)
        if refs_final:
            raise RuntimeError(f"Expected 0 refs/metafs after final cleanup, got {len(refs_final)}: {refs_final[:10]}")

        for gcmd in (["git", "pack-refs", "--all"], ["git", "gc", "--prune=now"], ["git", "fsck", "--strict", "--full"]):
            gres = run_cmd(gcmd, repo_dir, env)
            if gres.returncode != 0:
                raise RuntimeError(f"post-cleanup {' '.join(gcmd)} failed: {gres.stdout}\n{gres.stderr}")

        total_divergences = sum(r["divergences"] for r in results)
        total_forks = sum(r["forks"] for r in results)
        total_ext_swaps = sum(r["ext_swaps"] for r in ext_results)
        print(json.dumps({
            "ok": True,
            "schema_version": 2,
            "sqlite_user_version": user_ver,
            "nodes": args.nodes,
            "checkpoints_per_node": args.checkpoints,
            "ext_workers": args.ext_workers,
            "total_ext_swaps": total_ext_swaps,
            "ctrl_50_refs": len(ctrl_refs_after),
            "verified_live_snapshots": len(live_snap_shas),
            "verified_pins_survived_gc": len(created_pins),
            "deleted_audit_rows_mid_run": deleted_rows,
            "total_divergences": total_divergences,
            "total_forks": total_forks,
            "doctor_cache_nodes_rebuilt": doc_data.get("cache_nodes_rebuilt", 0),
            "doctor_cache_rows_rebuilt": doc_data.get("cache_rows_rebuilt", 0),
            "host_gc_runs": gc_runs,
            "prune_now_concurrent": args.prune_now_concurrent,
            "stuck_ops": stuck_ops,
            "stray_cursor_next": len(stray_cursor_next),
            "refs_after_stress": refs_peak_after_run,
            "refs_after_rm_before_gc": len(refs_before_gc),
            "refs_after_cleanup": len(refs_final),
            "gc_data": gc_d.get("data", {}),
            "elapsed_sec": round(elapsed, 2),
        }, indent=2))
        return 0
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
