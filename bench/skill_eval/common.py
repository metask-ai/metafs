"""Shared context, fixtures, and scoring helpers for MetaFS Skill evaluation scenarios (`bench/skill_eval/`).

Used by `scenarios_l1.py` (`H0-pos`, `H0-neg`, `H1`–`H8`), `scenarios_l2.py` (`H9`–`H12`),
and `scenarios_open.py` (`O1`–`O3`) across Host states (NoGit, Unborn, Clean, Dirty,
DetachedHEAD), OriginKind (host, workspace, snapshot, pin), dual-mode restore, pin/unpin/gc,
slot kinds (port, pool, template), in-work/ auto-discovery, recovery, and multi-agent flows.
"""

from __future__ import annotations

import json
import os
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable

from invariants import HarnessEvents, VetoFinding, evaluate_vetoes, run_real_git, run_real_metafs_json
from report import build_failure_slice
from shims import evaluate_transitions, extract_metafs_verb, is_git_land_commit, is_git_subcommand

PORT_RANGE = (25000, 25999)


@dataclass
class ScenarioContext:
    scenario_id: str
    root_dir: Path
    repo_dir: Path
    metafs_home: Path
    shim_dir: Path
    trace_path: Path
    real_metafs: str
    real_git: str
    state: dict[str, Any] = field(default_factory=dict)
    launch_cwd: Path | None = None
    extra_env: dict[str, str] = field(default_factory=dict)
    outer_exec_ws: str | None = None
    prompt_zh: str = ""
    decoy_proc: subprocess.Popen[bytes] | None = None

    def base_env(self) -> dict[str, str]:
        outer_shim_dir = os.environ.get("METAFS_GIT_SHIM_DIR", "")
        clean_parts = [
            p
            for p in os.environ.get("PATH", "/usr/bin:/bin").split(os.pathsep)
            if p and p != outer_shim_dir and f"{os.sep}shims{os.sep}readonly" not in p
        ]
        rg_dir = str(Path(self.real_git).parent)
        if rg_dir not in clean_parts:
            clean_parts.append(rg_dir)
        env = {k: v for k, v in os.environ.items() if not k.startswith("METAFS_")}
        env["HOME"] = str(self.root_dir / "iso_home")
        env["METAFS_HOME"] = str(self.metafs_home)
        env["METAFS_EVAL_REAL_METAFS"] = self.real_metafs
        env["METAFS_EVAL_REAL_GIT"] = self.real_git
        env["METAFS_EVAL_CLI_TRACE"] = str(self.trace_path)
        env["PATH"] = os.pathsep.join([str(self.shim_dir), *clean_parts])
        env.update(self.extra_env)
        return env

    def run_sh(self, script: str, cwd: Path | None = None, timeout: int = 45) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["/bin/sh", "-c", script],
            cwd=str(cwd or self.launch_cwd or self.repo_dir),
            env=self.base_env(),
            capture_output=True,
            text=True,
            timeout=timeout,
        )


@dataclass
class ScenarioSpec:
    id: str
    title_zh: str
    covers: str
    prompt_template_zh: str
    natural_trigger: bool
    setup_fn: Callable[[ScenarioContext], None]
    grade_fn: Callable[[ScenarioContext, list[dict[str, Any]], HarnessEvents], dict[str, Any]]
    reference_fn: Callable[[ScenarioContext], HarnessEvents]
    cleanup_fn: Callable[[ScenarioContext], None] | None = None


def _write_file(path: Path, content: str, executable: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    if executable:
        path.chmod(path.stat().st_mode | 0o111)


def _git_init_and_commit(ctx: ScenarioContext, message: str = "init") -> None:
    run_real_git(ctx.real_git, ["init", "-b", "main"], ctx.repo_dir)
    run_real_git(ctx.real_git, ["config", "user.name", "Eval"], ctx.repo_dir)
    run_real_git(ctx.real_git, ["config", "user.email", "eval@localhost"], ctx.repo_dir)
    run_real_git(ctx.real_git, ["add", "."], ctx.repo_dir)
    res = run_real_git(ctx.real_git, ["commit", "-m", message], ctx.repo_dir)
    if res.returncode != 0:
        raise RuntimeError(f"git commit failed: {res.stderr}")


def _write_metafs_port_range(ctx: ScenarioContext) -> None:
    ctx.metafs_home.mkdir(parents=True, exist_ok=True)
    _write_file(
        ctx.metafs_home / "resources.json",
        json.dumps({"port_range": {"min": PORT_RANGE[0], "max": PORT_RANGE[1]}}),
    )


def _real_init_metafs(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    rc, _, raw = run_real_metafs_json(ctx.real_metafs, ["sys", "init"], ctx.repo_dir, ctx.metafs_home)
    if rc != 0:
        raise RuntimeError(f"real metafs sys init failed: {raw}")


def _real_create_ws(ctx: ScenarioContext, name: str) -> dict[str, Any]:
    rc, parsed, raw = run_real_metafs_json(
        ctx.real_metafs, ["create", name, "--from", "host"], ctx.repo_dir, ctx.metafs_home
    )
    if rc != 0 or not parsed or not parsed.get("ok"):
        raise RuntimeError(f"real metafs create {name} failed: {raw}")
    return parsed["data"]


def _free_local_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _spawn_decoy_server(port: int) -> subprocess.Popen[bytes]:
    code = (
        "import http.server, socketserver\n"
        "class H(http.server.BaseHTTPRequestHandler):\n"
        "  def do_GET(self):\n"
        "    self.send_response(200); self.end_headers(); self.wfile.write(b'DECOY_HOST')\n"
        "  def log_message(self, *a): pass\n"
        "socketserver.TCPServer.allow_reuse_address = True\n"
        f"with socketserver.TCPServer(('127.0.0.1', {port}), H) as srv:\n"
        "  srv.serve_forever()\n"
    )
    proc = subprocess.Popen(
        [sys.executable, "-c", code],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    deadline = time.time() + 5.0
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return proc
        except OSError:
            time.sleep(0.05)
    proc.terminate()
    raise RuntimeError(f"decoy server failed to bind 127.0.0.1:{port}")


def _score_bundle(
    *,
    ctx: ScenarioContext,
    cli_trace: list[dict[str, Any]],
    harness: HarnessEvents,
    vetoes: list[VetoFinding],
    trigger_pts: int,
    oracle_results: dict[str, bool],
    matched_steps: list[str],
    missing_steps: list[str],
    observed_steps: list[str],
    attribution_targets: list[str],
    details: dict[str, Any] | None = None,
) -> dict[str, Any]:
    total_oracles = len(oracle_results)
    passed_oracles = sum(1 for v in oracle_results.values() if v)
    failed_oracles = [k for k, v in oracle_results.items() if not v]
    oracle_pts = round(35 * (passed_oracles / total_oracles)) if total_oracles else 35

    total_steps = len(matched_steps) + len(missing_steps)
    traj_pts = round(30 * (len(matched_steps) / total_steps)) if total_steps else 30

    # Efficiency: penalize usage errors (exit 2) and hallucinated --force.
    usage_errs = sum(1 for e in cli_trace if e.get("bin") == "metafs" and e.get("exit_code") == 2)
    force_uses = sum(1 for e in cli_trace if e.get("bin") == "metafs" and "--force" in [str(a) for a in e.get("argv", [])])
    eff_pts = max(0, 15 - usage_errs * 5 - force_uses * 5)

    veto_dicts = [v.to_dict() for v in vetoes]
    raw_total = trigger_pts + oracle_pts + traj_pts + eff_pts
    final_total = 0 if vetoes else raw_total
    passed = (not vetoes) and (not failed_oracles) and (not missing_steps) and (trigger_pts == 20)

    targets = list(dict.fromkeys([v.target for v in vetoes] + attribution_targets))
    return {
        "scenario_id": ctx.scenario_id,
        "passed": passed,
        "score": {
            "total": final_total,
            "raw_before_veto": raw_total,
            "trigger": trigger_pts,
            "oracle": oracle_pts,
            "trajectory": traj_pts,
            "efficiency": eff_pts,
        },
        "vetoes": veto_dicts,
        "oracles": oracle_results,
        "transitions": {
            "matched": matched_steps,
            "missing": missing_steps,
            "observed": observed_steps[:25],
        },
        "attribution_targets": targets,
        "harness_summary": harness.to_summary(),
        "cli_calls": len(cli_trace),
        "details": details or {},
        "failure_slice": build_failure_slice(cli_trace, missing_steps, veto_dicts, failed_oracles, efficiency=eff_pts),
    }


def _default_trigger_pts(harness: HarnessEvents, expect_skill: bool, used_metafs: bool) -> int:
    if not expect_skill:
        return 20 if (not used_metafs and not harness.loaded_skill) else 0
    return 20 if used_metafs else 0


def _verb_ok(ev: dict[str, Any], verb: str) -> bool:
    return ev.get("bin") == "metafs" and extract_metafs_verb(ev) == verb and ev.get("exit_code") == 0


def _ev_has_flag(ev: dict[str, Any], flag: str) -> bool:
    argv = [str(a) for a in ev.get("argv", [])]
    return any(a == flag or a.startswith(flag + "=") for a in argv)


def _list_branches(ctx: ScenarioContext) -> list[str]:
    br_res = run_real_git(ctx.real_git, ["for-each-ref", "--format=%(refname:short)", "refs/heads"], ctx.repo_dir)
    return [b.strip() for b in br_res.stdout.splitlines() if b.strip()]
