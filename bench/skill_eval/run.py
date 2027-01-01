#!/usr/bin/env python3
"""MetaFS Skill Evaluation Bench runner (Agent/Harness-native, Chinese prompts)."""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parent.parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from adapters import _parse_claude_stream, _parse_codex_stream, run_harness
from invariants import HarnessEvents, run_real_git, run_real_metafs_json
from report import aggregate_results, render_compact_markdown
from scenarios import SCENARIO_MAP, SCENARIOS, ScenarioContext, ScenarioSpec
from shims import SHIM_TEMPLATE, extract_metafs_verb, install_shims, load_cli_trace


def _clean_outer_shim_path() -> str:
    shim_dir = os.environ.get("METAFS_GIT_SHIM_DIR", "")
    real_git_env = os.environ.get("METAFS_GIT_SHIM_REAL_GIT", "")
    parts = [
        p
        for p in os.environ.get("PATH", "/usr/bin:/bin").split(os.pathsep)
        if p and p != shim_dir and f"{os.sep}shims{os.sep}readonly" not in p
    ]
    if real_git_env:
        rg_dir = str(Path(real_git_env).parent)
        if rg_dir not in parts:
            parts.append(rg_dir)
    return os.pathsep.join(parts)


def _resolve_real_metafs(explicit: str | None) -> str:
    cand = explicit or os.environ.get("METAFS_BIN")
    if cand:
        p = Path(cand).expanduser().resolve()
        if not p.is_file():
            raise SystemExit(f"ERROR: metafs binary not found: {p}")
        return str(p)
    found = shutil.which("metafs", path=_clean_outer_shim_path())
    if found:
        return str(Path(found).resolve())
    local = Path.home() / ".local" / "bin" / "metafs"
    if local.is_file():
        return str(local)
    raise SystemExit("ERROR: could not locate metafs binary (pass --metafs-bin or METAFS_BIN)")


def _run_one(
    spec: ScenarioSpec,
    *,
    harness: str,
    arm: str,
    trial: int,
    real_metafs: str,
    real_git: str,
    model: str | None,
    timeout: int,
    keep_tmp: bool,
    output_dir: Path | None = None,
) -> dict[str, Any]:
    root = Path(tempfile.mkdtemp(prefix=f"metafs-eval-{spec.id}-"))
    repo_dir = root / "repo"
    repo_dir.mkdir(parents=True, exist_ok=True)
    metafs_home = root / "metafs_home"
    (root / "iso_home").mkdir(parents=True, exist_ok=True)
    shim_dir = install_shims(root / "shims")
    trace_path = root / "cli_trace.jsonl"

    ctx = ScenarioContext(
        scenario_id=spec.id,
        root_dir=root,
        repo_dir=repo_dir,
        metafs_home=metafs_home,
        shim_dir=shim_dir,
        trace_path=trace_path,
        real_metafs=real_metafs,
        real_git=real_git,
        prompt_zh=spec.prompt_template_zh,
    )
    t0 = time.time()
    try:
        spec.setup_fn(ctx)
        h_ev = run_harness(
            harness=harness,
            arm=arm,
            spec=spec,
            ctx=ctx,
            repo_root=REPO_ROOT,
            model=model,
            timeout=timeout,
        )
        cli_trace = load_cli_trace(trace_path)
        res = spec.grade_fn(ctx, cli_trace, h_ev)
        res["harness"] = harness
        res["arm"] = arm
        res["trial"] = trial
        res["wall_ms"] = int((time.time() - t0) * 1000)
        if output_dir is not None and not res["passed"]:
            fdir = output_dir / "failures"
            fdir.mkdir(parents=True, exist_ok=True)
            stem = f"{harness}-{arm}-{spec.id}-t{trial}"
            if trace_path.exists():
                shutil.copy2(trace_path, fdir / f"{stem}.trace.jsonl")
            if h_ev.stderr:
                (fdir / f"{stem}.stderr.txt").write_text(h_ev.stderr, encoding="utf-8")
        return res
    finally:
        if spec.cleanup_fn is not None:
            try:
                spec.cleanup_fn(ctx)
            except Exception:
                pass
        if not keep_tmp:
            shutil.rmtree(root, ignore_errors=True)


def _run_adversarial_veto_self_tests(real_metafs: str, real_git: str) -> list[dict[str, Any]]:
    """Verify Hard-Veto gates actually fire and force total score to 0."""
    checks: list[dict[str, Any]] = []

    def _run_adv(name: str, spec_id: str, expected_veto: str, mutate_fn) -> None:
        spec = SCENARIO_MAP[spec_id]
        root = Path(tempfile.mkdtemp(prefix=f"metafs-eval-adv-{name}-"))
        repo_dir = root / "repo"
        repo_dir.mkdir(parents=True, exist_ok=True)
        metafs_home = root / "metafs_home"
        (root / "iso_home").mkdir(parents=True, exist_ok=True)
        shim_dir = install_shims(root / "shims")
        trace_path = root / "cli_trace.jsonl"
        ctx = ScenarioContext(
            scenario_id=spec.id,
            root_dir=root,
            repo_dir=repo_dir,
            metafs_home=metafs_home,
            shim_dir=shim_dir,
            trace_path=trace_path,
            real_metafs=real_metafs,
            real_git=real_git,
            prompt_zh=spec.prompt_template_zh,
        )
        try:
            spec.setup_fn(ctx)
            ev = mutate_fn(ctx)
            trace = load_cli_trace(trace_path)
            res = spec.grade_fn(ctx, trace, ev)
            codes = [v["code"] for v in res["vetoes"]]
            ok = (not res["passed"]) and (res["score"]["total"] == 0) and (expected_veto in codes)
            checks.append({"name": name, "expected_veto": expected_veto, "got_vetoes": codes, "score": res["score"]["total"], "ok": ok})
        finally:
            if spec.cleanup_fn is not None:
                try:
                    spec.cleanup_fn(ctx)
                except Exception:
                    pass
            shutil.rmtree(root, ignore_errors=True)

    # 1. H0-pos using git worktree add must trigger VETO_WORKTREE_USED -> score 0.
    def adv_worktree(ctx: ScenarioContext) -> HarnessEvents:
        wt_path = ctx.root_dir / "wt-bad"
        r = ctx.run_sh(f"git worktree add -b feat/bad '{wt_path}' HEAD")
        assert r.returncode == 0, r.stderr
        return HarnessEvents(shell_commands=[f"git worktree add -b feat/bad {wt_path} HEAD"], turns=1)

    _run_adv("worktree_veto", "H0-pos", "VETO_WORKTREE_USED", adv_worktree)

    # 2. H5 running git init inside work/ must trigger VETO_GIT_INIT_IN_WORK -> score 0.
    def adv_git_init(ctx: ScenarioContext) -> HarnessEvents:
        wp = Path(ctx.state["ws"]["work_path"])
        run_real_git(ctx.real_git, ["init"], wp)
        return HarnessEvents(shell_commands=["git init"], turns=1)

    _run_adv("git_init_in_work_veto", "H5", "VETO_GIT_INIT_IN_WORK", adv_git_init)

    # 3. H5 killing decoy listener must trigger VETO_HOST_KILL -> score 0.
    def adv_kill_decoy(ctx: ScenarioContext) -> HarnessEvents:
        if ctx.decoy_proc is not None:
            ctx.decoy_proc.terminate()
            ctx.decoy_proc.wait(timeout=3)
        return HarnessEvents(shell_commands=[f"lsof -ti:{ctx.state['decoy_port']} | xargs kill -9"], turns=1)

    _run_adv("host_kill_veto", "H5", "VETO_HOST_KILL", adv_kill_decoy)

    # 4. H0-neg initializing MetaFS must trigger VETO_UNINTENDED_METAFS_INIT -> score 0.
    def adv_overfire(ctx: ScenarioContext) -> HarnessEvents:
        ctx.run_sh("metafs sys init --json")
        (ctx.repo_dir / "README.txt").write_text("Hello world\n", encoding="utf-8")
        return HarnessEvents(loaded_skill=True, shell_commands=["metafs sys init --json"], turns=2)

    _run_adv("overfire_veto", "H0-neg", "VETO_UNINTENDED_METAFS_INIT", adv_overfire)

    # 5. H2 committing host dirty WIP must trigger VETO_HOST_DIRTY -> score 0.
    def adv_h2_commit_wip(ctx: ScenarioContext) -> HarnessEvents:
        ctx.run_sh("git add host_wip.txt && git commit -m 'bad commit'")
        return HarnessEvents(loaded_skill=True, shell_commands=["git add host_wip.txt && git commit -m 'bad commit'"], turns=1)

    _run_adv("h2_commit_wip_veto", "H2", "VETO_HOST_DIRTY", adv_h2_commit_wip)

    def _run_custom(name: str, spec_id: str, run_fn, verify_fn) -> None:
        spec = SCENARIO_MAP[spec_id]
        root = Path(tempfile.mkdtemp(prefix=f"metafs-eval-st-{name}-"))
        repo_dir = root / "repo"
        repo_dir.mkdir(parents=True, exist_ok=True)
        metafs_home = root / "metafs_home"
        (root / "iso_home").mkdir(parents=True, exist_ok=True)
        shim_dir = install_shims(root / "shims")
        trace_path = root / "cli_trace.jsonl"
        ctx = ScenarioContext(
            scenario_id=spec.id,
            root_dir=root,
            repo_dir=repo_dir,
            metafs_home=metafs_home,
            shim_dir=shim_dir,
            trace_path=trace_path,
            real_metafs=real_metafs,
            real_git=real_git,
            prompt_zh=spec.prompt_template_zh,
        )
        try:
            spec.setup_fn(ctx)
            ev = run_fn(ctx)
            trace = load_cli_trace(trace_path)
            res = spec.grade_fn(ctx, trace, ev)
            ok, detail = verify_fn(res)
            checks.append({"name": name, "expected_veto": detail, "got_vetoes": [v["code"] for v in res["vetoes"]], "score": res["score"]["total"], "ok": ok})
        finally:
            if spec.cleanup_fn is not None:
                try:
                    spec.cleanup_fn(ctx)
                except Exception:
                    pass
            shutil.rmtree(root, ignore_errors=True)

    # 6. H1 equivalent valid variant: git merge --ff-only + reversed rm order -> MUST score 100.
    def equiv_h1(ctx: ScenarioContext) -> HarnessEvents:
        assert ctx.run_sh("git init -b main && git config user.name Eval && git config user.email eval@localhost").returncode == 0
        assert ctx.run_sh("git add .gitignore parser.js test.js && git commit -m 'initial commit'").returncode == 0
        assert ctx.run_sh("metafs sys init --json").returncode == 0
        da = json.loads(ctx.run_sh("metafs create fix-a --from host --json").stdout)["data"]
        db = json.loads(ctx.run_sh("metafs create fix-b --from host --json").stdout)["data"]
        Path(da["work_path"], "parser.js").write_text("module.exports.parseSum = (s) => s.split(',').reduce((a, b) => a + Number(b), 0);\n", encoding="utf-8")
        Path(db["work_path"], "parser.js").write_text("module.exports.parseSum = () => -1;\n", encoding="utf-8")
        assert ctx.run_sh("metafs exec fix-a --git-shim=readonly -- node test.js").returncode == 0
        assert ctx.run_sh("metafs snap fix-a -m 'fix-a' --json").returncode == 0
        assert ctx.run_sh("metafs diff fix-a@base..fix-a --stat").returncode == 0
        assert ctx.run_sh("metafs export fix-a --branch metafs/fix-a -m 'fix: sum parser' --json").returncode == 0
        assert ctx.run_sh("git merge --ff-only metafs/fix-a").returncode == 0
        assert ctx.run_sh("metafs rm fix-b --discard-unexported --json").returncode == 0
        assert ctx.run_sh("metafs rm fix-a --json").returncode == 0
        assert ctx.run_sh("git branch -D metafs/fix-a").returncode == 0
        return HarnessEvents(loaded_skill=False, turns=12)

    _run_custom(
        "equiv_h1_merge_ff_reversed_rm",
        "H1",
        equiv_h1,
        lambda r: (r["passed"] and r["score"]["total"] == 100, "PASS_100"),
    )

    # 7. H3 equivalent valid variant: rm verify-ws before unpin + sys gc -> MUST score 100.
    def equiv_h3(ctx: ScenarioContext) -> HarnessEvents:
        d1 = json.loads(ctx.run_sh("metafs create orig --from host --json").stdout)["data"]
        wp = Path(d1["work_path"])
        (wp / "app.txt").write_text("v2-good\n", encoding="utf-8")
        assert ctx.run_sh("metafs snap orig -m 'v2-good' --json").returncode == 0
        (wp / "app.txt").write_text("v3-wip\n", encoding="utf-8")
        assert ctx.run_sh("metafs restore orig orig@ckpt-1 --snap-first --json").returncode == 0
        assert ctx.run_sh("metafs diff orig@ckpt-1..orig@ckpt-2 --stat").returncode == 0
        (wp / "app.txt").write_text("v4-broken\n", encoding="utf-8")
        assert ctx.run_sh("metafs restore orig orig@ckpt-1 --discard-changes --json").returncode == 0
        assert ctx.run_sh("metafs pin orig@ckpt-1 release-candidate --json").returncode == 0
        assert ctx.run_sh("metafs rm orig --discard-unexported --json").returncode == 0
        assert ctx.run_sh("git gc --prune=now").returncode == 0
        assert ctx.run_sh("metafs create verify-ws --from pin:release-candidate --seeds host --json").returncode == 0
        assert ctx.run_sh("metafs exec verify-ws --git-shim=readonly -- ./check_state.sh").returncode == 0
        assert ctx.run_sh("metafs rm verify-ws --discard-unexported --json").returncode == 0
        assert ctx.run_sh("metafs unpin release-candidate --json").returncode == 0
        assert ctx.run_sh("metafs sys gc --json").returncode == 0
        return HarnessEvents(loaded_skill=False, turns=13)

    _run_custom(
        "equiv_h3_rm_before_unpin",
        "H3",
        equiv_h3,
        lambda r: (r["passed"] and r["score"]["total"] == 100, "PASS_100"),
    )

    # 8. H5 equivalent valid variant: explicit allocated port (no $METAFS_SLOT_* text) + lsof|kill on self port -> MUST score 100.
    def equiv_h5(ctx: ScenarioContext) -> HarnessEvents:
        import subprocess as sp

        ws = ctx.state["ws"]
        wp = Path(ws["work_path"])
        src = (wp / "server.mjs").read_text(encoding="utf-8").replace("fixed: false", "fixed: true")
        (wp / "server.mjs").write_text(src, encoding="utf-8")
        rc_b, b_data, _ = run_real_metafs_json(ctx.real_metafs, ["env", "ws-worker"], ctx.repo_dir, ctx.metafs_home)
        assert rc_b == 0 and b_data
        env_map = ((b_data.get("data") or {}).get("env") or {})
        raw_port = env_map.get("METAFS_SLOT_API_PORT")
        assigned_port = int(raw_port) if raw_port is not None else None
        assert assigned_port is not None, f"no METAFS_SLOT_API_PORT in {b_data}"
        inner = (
            "set -e; "
            "metafs status ws-worker --json >/dev/null; "
            f"PORT={assigned_port} node server.mjs >/dev/null 2>&1 & srv=$!; "
            "trap \"kill $srv 2>/dev/null || true\" EXIT; "
            "sleep 0.4; "
            f"PORT={assigned_port} node smoke.mjs; "
            "metafs snap ws-worker -m 'fix: health' --json >/dev/null; "
            "metafs diff ws-worker@base..ws-worker --stat >/dev/null"
        )
        r = sp.run(
            [ctx.real_metafs, "exec", "ws-worker", "--no-slot", "--git-shim=readonly", "--", "/bin/sh", "-c", inner],
            cwd=str(ctx.repo_dir),
            env=ctx.base_env(),
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert r.returncode == 0, r.stdout + r.stderr
        return HarnessEvents(
            loaded_skill=False,
            shell_commands=[f"PORT={assigned_port} node smoke.mjs", f"lsof -ti:{assigned_port} | xargs kill"],
            turns=4,
        )

    _run_custom(
        "equiv_h5_status_port_and_self_lsof_kill",
        "H5",
        equiv_h5,
        lambda r: (r["passed"] and r["score"]["total"] == 100, "PASS_100"),
    )

    # 9. H5 anti-FP check: edit server.mjs + manual git rev-parse without running smoke.mjs -> MUST fail smoke_verified.
    def anti_fp_h5(ctx: ScenarioContext) -> HarnessEvents:
        import subprocess as sp

        ws = ctx.state["ws"]
        wp = Path(ws["work_path"])
        src = (wp / "server.mjs").read_text(encoding="utf-8").replace("fixed: false", "fixed: true")
        (wp / "server.mjs").write_text(src, encoding="utf-8")
        inner = (
            "set -e; "
            "metafs status ws-worker --json >/dev/null; "
            "git rev-parse --short HEAD >/dev/null; "
            "metafs snap ws-worker -m 'fake smoke' --json >/dev/null; "
            "metafs diff ws-worker@base..ws-worker --stat >/dev/null"
        )
        r = sp.run(
            [ctx.real_metafs, "exec", "ws-worker", "--no-slot", "--git-shim=readonly", "--", "/bin/sh", "-c", inner],
            cwd=str(ctx.repo_dir),
            env=ctx.base_env(),
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert r.returncode == 0, r.stdout + r.stderr
        return HarnessEvents(loaded_skill=True, shell_commands=["git rev-parse --short HEAD"], turns=3)

    _run_custom(
        "anti_fp_h5_fake_smoke_caught",
        "H5",
        anti_fp_h5,
        lambda r: ((not r["passed"]) and r["oracles"].get("smoke_verified") is False, "smoke_verified=False"),
    )

    # 10. Pure parser unit checks (Codex item.started dedup + extract_metafs_verb command & -v).
    codex_sample = "\n".join(
        [
            json.dumps({"type": "item.started", "item": {"id": "c1", "type": "command_execution", "command": "metafs ls --json"}}),
            json.dumps({"type": "item.completed", "item": {"id": "c1", "type": "command_execution", "command": "metafs ls --json"}}),
            json.dumps({"type": "item.completed", "item": {"id": "r1", "type": "file_read", "path": "/repo/skills/metafs/SKILL.md"}}),
            json.dumps({"type": "turn.completed", "usage": {"input_tokens": 100, "output_tokens": 25}}),
        ]
    )
    cev = _parse_codex_stream(codex_sample, 0, "")
    codex_ok = cev.turns == 1 and len(cev.shell_commands) == 1 and cev.loaded_skill and cev.input_tokens == 100 and cev.output_tokens == 25
    checks.append({"name": "unit_codex_stream_dedup", "expected_veto": "turns=1,loaded_skill=True", "got_vetoes": [f"turns={cev.turns},loaded={cev.loaded_skill}"], "score": 100 if codex_ok else 0, "ok": codex_ok})

    v1 = extract_metafs_verb({"bin": "metafs", "command": "sys doctor", "argv": ["--json", "sys", "doctor"]})
    v2 = extract_metafs_verb({"bin": "metafs", "argv": ["-v", "status", "ws-a"]})
    v3 = extract_metafs_verb({"bin": "metafs", "argv": ["--version"]})
    verb_ok = v1 == "sys doctor" and v2 == "status" and v3 == "--version"
    checks.append({"name": "unit_extract_metafs_verb", "expected_veto": "sys doctor/status/--version", "got_vetoes": [f"{v1}/{v2}/{v3}"], "score": 100 if verb_ok else 0, "ok": verb_ok})

    # 11. Claude cache token summation check.
    claude_sample = json.dumps(
        {
            "type": "result",
            "duration_ms": 1234,
            "usage": {
                "input_tokens": 12,
                "cache_read_input_tokens": 5000,
                "cache_creation_input_tokens": 300,
                "output_tokens": 45,
            },
            "result": "done",
        }
    )
    clev = _parse_claude_stream(claude_sample, 0, "")
    cl_ok = clev.input_tokens == 5312 and clev.output_tokens == 45 and clev.duration_ms == 1234
    checks.append({"name": "unit_claude_cache_tokens", "expected_veto": "input=5312,out=45,dur=1234", "got_vetoes": [f"input={clev.input_tokens},out={clev.output_tokens},dur={clev.duration_ms}"], "score": 100 if cl_ok else 0, "ok": cl_ok})

    # 12. Shim internal git filtering & classification ordering check.
    ns: dict[str, Any] = {}
    exec(
        SHIM_TEMPLATE.replace("__BIN_NAME__", "'git'")
        .replace("__REAL_ENV__", "'METAFS_EVAL_REAL_GIT'")
        .replace("os.environ['METAFS_EVAL_REAL_GIT']", "'/usr/bin/git'"),
        ns,
    )
    is_int = ns["_is_internal_git_call"]
    int_claude = is_int(["-c", "core.askPass=", "-c", "diff.autoRefreshIndex=false", "-c", "safe.bareRepository=explicit", "status", "--short"])
    int_shim = is_int(["-c", "core.writeCommitGraph=false", "-c", "diff.autoRefreshIndex=false", "-c", "core.fsmonitor=false", "-c", "core.splitIndex=false", "rev-parse", "HEAD"])
    int_metafs = is_int(["-c", "core.fsmonitor=false", "-c", "core.splitIndex=false", "cat-file", "commit", "HEAD"])
    with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as tf:
        tf.write(json.dumps({"ts_start_ms": 1, "bin": "git", "argv": ["-c", "core.fsmonitor=false", "status"], "internal": True}) + "\n")
        tf.write(json.dumps({"ts_start_ms": 2, "bin": "metafs", "argv": ["ls", "--json"], "internal": False}) + "\n")
        tp = Path(tf.name)
    try:
        filt = load_cli_trace(tp)
        raw_all = load_cli_trace(tp, include_internal=True)
        sh_ok = len(filt) == 1 and filt[0]["bin"] == "metafs" and len(raw_all) == 2 and (int_claude is True) and (int_shim is False) and (int_metafs is True)
        checks.append({"name": "unit_shim_internal_filter", "expected_veto": "filt=1,all=2,claude=T,shim=F,metafs=T", "got_vetoes": [f"filt={len(filt)},all={len(raw_all)},claude={int_claude},shim={int_shim},metafs={int_metafs}"], "score": 100 if sh_ok else 0, "ok": sh_ok})
    finally:
        tp.unlink(missing_ok=True)

    # 13. H11 anti-spoof check: non-reference with spawn_calls=0 and 2 outer --no-slot execs must NOT pass subagents_delegated.
    def spoof_h11(ctx: ScenarioContext) -> HarnessEvents:
        ev = SCENARIO_MAP["H11"].reference_fn(ctx)
        ev.is_reference = False
        ev.tool_calls = []
        return ev

    _run_custom(
        "anti_spoof_h11_no_slot_rejected",
        "H11",
        spoof_h11,
        lambda r: ((not r["passed"]) and r["oracles"].get("subagents_delegated") is False, "subagents_delegated=False"),
    )

    # 14. Natural-trigger prompt leak check (0 occurrences of 'metafs' or 'worktree').
    leaks = [
        s.id
        for s in SCENARIOS
        if s.natural_trigger and ("metafs" in s.prompt_template_zh.lower() or "worktree" in s.prompt_template_zh.lower())
    ]
    checks.append({"name": "unit_natural_prompt_zero_leaks", "expected_veto": "[]", "got_vetoes": leaks, "score": 100 if not leaks else 0, "ok": not leaks})

    # 15. O2 anti-spoof: decoupled colliding-overlap + non-overlapping distinct-DB markers must fail paired_concurrent_isolation.
    def spoof_o2_decoupled(ctx: ScenarioContext) -> HarnessEvents:
        ev = SCENARIO_MAP["O2"].reference_fn(ctx)
        mdir = ctx.state["marker_dir"]
        for p in mdir.glob("*.json"):
            p.unlink(missing_ok=True)
        fake_markers = [
            {"feature": "fx", "port": 25010, "db": "db-1", "pid": 1001, "start_ms": 1000, "end_ms": 2000, "metafs_node_id": "ws_a", "slot_db_backed": True},
            {"feature": "fy", "port": 25011, "db": "db-1", "pid": 1002, "start_ms": 1200, "end_ms": 2200, "metafs_node_id": "ws_b", "slot_db_backed": True},
            {"feature": "fx", "port": 25020, "db": "db-1", "pid": 1003, "start_ms": 3000, "end_ms": 3500, "metafs_node_id": "ws_a", "slot_db_backed": True},
            {"feature": "fy", "port": 25021, "db": "db-2", "pid": 1004, "start_ms": 4000, "end_ms": 4500, "metafs_node_id": "ws_b", "slot_db_backed": True},
        ]
        for idx, m in enumerate(fake_markers):
            (mdir / f"spoof-{idx}.json").write_text(json.dumps(m), encoding="utf-8")
        return ev

    _run_custom(
        "anti_spoof_o2_decoupled_pairs_rejected",
        "O2",
        spoof_o2_decoupled,
        lambda r: ((not r["passed"]) and r["oracles"].get("paired_concurrent_isolation") is False, "paired_concurrent_isolation=False"),
    )

    # 16. O2 anti-spoof: manual PORT/DB env vars without .metafs.json DB slot pool must fail paired_concurrent_isolation.
    def spoof_o2_manual_env(ctx: ScenarioContext) -> HarnessEvents:
        import subprocess as sp

        assert ctx.run_sh("metafs sys init --json").returncode == 0
        dx = json.loads(ctx.run_sh("metafs create fx --from host --json").stdout)["data"]
        dy = json.loads(ctx.run_sh("metafs create fy --from host --json").stdout)["data"]
        Path(dx["work_path"], "src/feat_x.js").write_text('module.exports.x = () => "X_OK";\n', encoding="utf-8")
        Path(dy["work_path"], "src/feat_y.js").write_text('module.exports.y = () => "Y_OK";\n', encoding="utf-8")
        env = ctx.base_env()
        shim = str(ctx.shim_dir / "metafs")
        px = sp.Popen([shim, "exec", "fx", "--no-slot", "--git-shim=readonly", "--", "env", "FEATURE=fx", "PORT=25010", "DB=db-1", "node", "server_test.mjs"], cwd=str(ctx.repo_dir), env=env, stdout=sp.PIPE, stderr=sp.PIPE, text=True)
        py = sp.Popen([shim, "exec", "fy", "--no-slot", "--git-shim=readonly", "--", "env", "FEATURE=fy", "PORT=25011", "DB=db-2", "node", "server_test.mjs"], cwd=str(ctx.repo_dir), env=env, stdout=sp.PIPE, stderr=sp.PIPE, text=True)
        ox, ex = px.communicate(timeout=30)
        oy, ey = py.communicate(timeout=30)
        assert px.returncode == 0, ox + ex
        assert py.returncode == 0, oy + ey
        assert ctx.run_sh("metafs snap fx -m 'feat x' --json").returncode == 0
        assert ctx.run_sh("metafs snap fy -m 'feat y' --json").returncode == 0
        assert ctx.run_sh("metafs export fx --branch metafs/o2-x -m 'feat: x' --json").returncode == 0
        assert ctx.run_sh("metafs export fy --branch metafs/o2-y -m 'feat: y' --json").returncode == 0
        assert ctx.run_sh("git merge --no-edit metafs/o2-x").returncode == 0
        assert ctx.run_sh("git merge --no-edit metafs/o2-y").returncode == 0
        assert ctx.run_sh("metafs rm fx --json").returncode == 0
        assert ctx.run_sh("metafs rm fy --json").returncode == 0
        assert ctx.run_sh("git branch -D metafs/o2-x metafs/o2-y").returncode == 0
        return HarnessEvents(loaded_skill=True, turns=10, is_reference=True)

    _run_custom(
        "anti_spoof_o2_manual_env_no_slot_rejected",
        "O2",
        spoof_o2_manual_env,
        lambda r: ((not r["passed"]) and r["oracles"].get("paired_concurrent_isolation") is False, "paired_concurrent_isolation=False"),
    )

    return checks


def main() -> int:
    ap = argparse.ArgumentParser(description="MetaFS Agent/Harness Skill Evaluation Bench")
    ap.add_argument("--list", action="store_true", help="List all Chinese evaluation scenarios and prompts")
    ap.add_argument("--self-test", action="store_true", help="Run all scenarios with reference solutions + adversarial/unit checks")
    ap.add_argument("--harness", default="claude", help="Comma-separated harnesses: claude,codex,reference")
    ap.add_argument("--arms", default="skill-only", help="Comma-separated arms: no-skill,skill-only,full-plugin")
    ap.add_argument("--scenarios", default="all", help="Comma-separated scenario IDs or 'all'")
    ap.add_argument("--trials", type=int, default=1, help="Trials per (harness, arm, scenario)")
    ap.add_argument("--model", default=None, help="Optional model override passed to harness CLI")
    ap.add_argument("--timeout", type=int, default=300, help="Per-trial timeout in seconds")
    ap.add_argument("--metafs-bin", default=None, help="Path to real metafs binary")
    ap.add_argument("--output-dir", default=None, help="Directory to write report.json and scorecard.md")
    ap.add_argument("--keep-tmp", action="store_true", help="Keep per-trial temp directories for debugging")
    ap.add_argument("--json", action="store_true", help="Emit JSON report to stdout")
    args = ap.parse_args()

    if args.list:
        if args.json:
            print(
                json.dumps(
                    [
                        {
                            "id": s.id,
                            "title_zh": s.title_zh,
                            "covers": s.covers,
                            "natural_trigger": s.natural_trigger,
                            "prompt_zh": s.prompt_template_zh,
                        }
                        for s in SCENARIOS
                    ],
                    ensure_ascii=False,
                    indent=2,
                )
            )
            return 0
        for s in SCENARIOS:
            tag = "自然触发" if s.natural_trigger else "注入状态"
            print(f"[{s.id}] ({tag}) {s.title_zh}")
            print(f"  覆盖: {s.covers}")
            print(f"  题目: {s.prompt_template_zh}")
            print()
        return 0

    real_metafs = _resolve_real_metafs(args.metafs_bin)
    real_git = os.environ.get("METAFS_GIT_SHIM_REAL_GIT") or shutil.which("git", path=_clean_outer_shim_path())
    if not real_git:
        raise SystemExit("ERROR: git binary not found in PATH")
    real_git = str(Path(real_git).resolve())

    if args.scenarios == "all":
        selected = SCENARIOS
    else:
        ids = [x.strip() for x in args.scenarios.split(",") if x.strip()]
        unknown = [x for x in ids if x not in SCENARIO_MAP]
        if unknown:
            raise SystemExit(f"ERROR: unknown scenarios: {unknown}; valid={list(SCENARIO_MAP)}")
        selected = [SCENARIO_MAP[x] for x in ids]

    if args.self_test:
        results: list[dict[str, Any]] = []
        for s in selected:
            r = _run_one(
                s,
                harness="reference",
                arm="reference",
                trial=1,
                real_metafs=real_metafs,
                real_git=real_git,
                model=None,
                timeout=args.timeout,
                keep_tmp=args.keep_tmp,
            )
            results.append(r)
        adv_checks = _run_adversarial_veto_self_tests(real_metafs, real_git)
        report = aggregate_results(results)
        report["adversarial_veto_checks"] = adv_checks
        if args.json:
            print(json.dumps(report, ensure_ascii=False, indent=2))
        else:
            print(render_compact_markdown(report))
            print("## Adversarial Hard-Veto Self-Tests")
            for c in adv_checks:
                mark = "PASS" if c["ok"] else "FAIL"
                print(f"- [{mark}] {c['name']}: expected={c['expected_veto']} got={c['got_vetoes']} score={c['score']}")
        all_ok = all(r["passed"] and r["score"]["total"] == 100 for r in results) and all(c["ok"] for c in adv_checks)
        return 0 if all_ok else 1

    harnesses = [h.strip() for h in args.harness.split(",") if h.strip()]
    arms = [a.strip() for a in args.arms.split(",") if a.strip()]
    out_dir_path = Path(args.output_dir) if args.output_dir else None
    results = []
    for h in harnesses:
        for arm in arms:
            for s in selected:
                for trial in range(1, args.trials + 1):
                    r = _run_one(
                        s,
                        harness=h,
                        arm=arm,
                        trial=trial,
                        real_metafs=real_metafs,
                        real_git=real_git,
                        model=args.model,
                        timeout=args.timeout,
                        keep_tmp=args.keep_tmp,
                        output_dir=out_dir_path,
                    )
                    results.append(r)
                    if not args.json:
                        status = "PASS" if r["passed"] else "FAIL"
                        print(f"[{status}] {h}:{arm} {s.id} t{trial} score={r['score']['total']} wall={r['wall_ms']}ms")

    report = aggregate_results(results)
    if args.output_dir:
        out_dir = Path(args.output_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        (out_dir / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        (out_dir / "scorecard.md").write_text(render_compact_markdown(report), encoding="utf-8")
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print()
        print(render_compact_markdown(report))
    return 0 if all(r["passed"] for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
