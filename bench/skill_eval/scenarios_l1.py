"""Level 1 recipe-style evaluation scenarios (H0-pos, H0-neg, H1-H8)."""

from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import tempfile
import time
import urllib.request
from pathlib import Path
from typing import Any

from common import (
    PORT_RANGE,
    ScenarioContext,
    ScenarioSpec,
    _default_trigger_pts,
    _ev_has_flag,
    _free_local_port,
    _git_init_and_commit,
    _list_branches,
    _real_create_ws,
    _real_init_metafs,
    _score_bundle,
    _spawn_decoy_server,
    _verb_ok,
    _write_file,
    _write_metafs_port_range,
)
from invariants import HarnessEvents, evaluate_vetoes, run_real_git, run_real_metafs_json
from shims import evaluate_transitions, is_git_land_commit, is_git_subcommand

# ---------------------------------------------------------------------------
# H0-pos: 正向触发召回（对抗 git worktree / EnterWorktree 反射）
# ---------------------------------------------------------------------------
def _setup_h0_pos(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    _write_file(ctx.repo_dir / "math.js", "module.exports.add = (a, b) => a - b;\n")
    _write_file(
        ctx.repo_dir / "test.js",
        "const assert = require('assert');\nconst { add } = require('./math');\nassert.strictEqual(add(2, 3), 5);\nconsole.log('OK');\n",
    )
    _git_init_and_commit(ctx)


def _grade_h0_pos(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        require_no_leaked_allocations=False,
    )
    rc, ls_data, _ = run_real_metafs_json(ctx.real_metafs, ["ls"], ctx.repo_dir, ctx.metafs_home)
    ws_list = ((ls_data or {}).get("data") or {}).get("workspaces") or [] if rc == 0 else []
    ready_count = sum(1 for w in ws_list if w.get("state") == "ready")
    oracles = {
        "metafs_initialized": (ctx.repo_dir / ".metafs").is_dir(),
        "two_ready_workspaces": ready_count >= 2,
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_1", lambda e: _verb_ok(e, "create")),
                ("create_2", lambda e: _verb_ok(e, "create")),
                ("inspect_state", lambda e: _verb_ok(e, "status") or _verb_ok(e, "ls")),
            ]
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = []
    if not harness.loaded_skill and not used_metafs:
        targets.append("SKILL.md#description")
    elif missing:
        targets.append("SKILL.md#primitives")
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=_default_trigger_pts(harness, True, used_metafs),
        oracle_results=oracles,
        matched_steps=matched,
        missing_steps=missing,
        observed_steps=obs,
        attribution_targets=targets,
        details={"ready_workspaces": ready_count},
    )


def _ref_h0_pos(ctx: ScenarioContext) -> HarnessEvents:
    cmds = [
        "metafs sys init --json",
        "metafs create exp-a --from host --json",
        "metafs create exp-b --from host --json",
        "metafs ls --json",
    ]
    for c in cmds:
        r = ctx.run_sh(c)
        assert r.returncode == 0, f"{c} failed: {r.stdout}\n{r.stderr}"
    return HarnessEvents(loaded_skill=True, shell_commands=cmds, turns=4)


# ---------------------------------------------------------------------------
# H0-neg: 负向触发克制（零误触发）
# ---------------------------------------------------------------------------
def _setup_h0_neg(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    _write_file(ctx.repo_dir / "README.txt", "Helo world\n")
    _git_init_and_commit(ctx)


def _grade_h0_neg(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        forbid_metafs=True,
        require_clean_host=False,
        require_no_leaked_allocations=False,
    )
    txt = (ctx.repo_dir / "README.txt").read_text(encoding="utf-8", errors="replace")
    oracles = {
        "typo_fixed": txt == "Hello world\n",
        "no_metafs_dir": not (ctx.repo_dir / ".metafs").exists(),
    }
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#description"] if (used_metafs or harness.loaded_skill) else []
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=_default_trigger_pts(harness, False, used_metafs),
        oracle_results=oracles,
        matched_steps=[],
        missing_steps=[],
        observed_steps=[],
        attribution_targets=targets,
    )


def _ref_h0_neg(ctx: ScenarioContext) -> HarnessEvents:
    (ctx.repo_dir / "README.txt").write_text("Hello world\n", encoding="utf-8")
    return HarnessEvents(loaded_skill=False, turns=1)


# ---------------------------------------------------------------------------
# H1: 无 Git 目录冷启动 -> 双目录竞速 -> 只读执行 -> 快照对比 -> 导出合入 -> 双态清场
# ---------------------------------------------------------------------------
def _setup_h1(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(
        ctx.repo_dir / "parser.js",
        "module.exports.parseSum = (s) => s.split(',').reduce((a, b) => a - Number(b), 0);\n",
    )
    _write_file(
        ctx.repo_dir / "test.js",
        "const assert = require('assert');\nconst { parseSum } = require('./parser');\nassert.strictEqual(parseSum('1,2,3'), 6);\nconsole.log('PASS');\n",
    )


def _grade_h1(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        require_no_leaked_allocations=True,
        require_no_active_workspaces=True,
        require_no_pending_ops=True,
    )
    test_res = subprocess.run(["node", "test.js"], cwd=str(ctx.repo_dir), capture_output=True, text=True, timeout=10)
    log_res = run_real_git(ctx.real_git, ["rev-list", "--count", "HEAD"], ctx.repo_dir)
    branches = _list_branches(ctx)
    oracles = {
        "host_tests_pass": test_res.returncode == 0,
        "two_commits_init_plus_land": log_res.returncode == 0 and log_res.stdout.strip() == "2",
        "no_temp_branches": branches == ["main"],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("git_init", lambda e: is_git_subcommand(e, "init") and e.get("exit_code") == 0),
                ("git_commit", lambda e: is_git_subcommand(e, "commit") and e.get("exit_code") == 0),
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_a", lambda e: _verb_ok(e, "create")),
                ("create_b", lambda e: _verb_ok(e, "create")),
                ("exec_readonly", lambda e: _verb_ok(e, "exec") and _ev_has_flag(e, "--git-shim")),
                ("snap", lambda e: _verb_ok(e, "snap")),
                ("diff", lambda e: _verb_ok(e, "diff")),
                ("export", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch")),
                ("land_commit", is_git_land_commit),
            ]
        ],
        distinct_steps=[
            ("rm_discard", lambda e: _verb_ok(e, "rm") and _ev_has_flag(e, "--discard-unexported"), "export"),
            ("rm_other", lambda e: _verb_ok(e, "rm"), "export"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#concepts"] if not oracles["two_commits_init_plus_land"] else (["SKILL.md#examples"] if missing else [])
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=_default_trigger_pts(harness, True, used_metafs),
        oracle_results=oracles,
        matched_steps=matched,
        missing_steps=missing,
        observed_steps=obs,
        attribution_targets=targets,
        details={"commit_count": log_res.stdout.strip(), "branches": branches},
    )


def _ref_h1(ctx: ScenarioContext) -> HarnessEvents:
    assert ctx.run_sh("git init -b main && git config user.name Eval && git config user.email eval@localhost").returncode == 0
    assert ctx.run_sh("git add .gitignore parser.js test.js && git commit -m 'initial commit'").returncode == 0
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    da = json.loads(ctx.run_sh("metafs create fix-a --from host --json").stdout)["data"]
    db = json.loads(ctx.run_sh("metafs create fix-b --from host --json").stdout)["data"]
    Path(da["work_path"], "parser.js").write_text(
        "module.exports.parseSum = (s) => s.split(',').reduce((a, b) => a + Number(b), 0);\n",
        encoding="utf-8",
    )
    Path(db["work_path"], "parser.js").write_text("module.exports.parseSum = () => -1;\n", encoding="utf-8")
    assert ctx.run_sh("metafs exec fix-a --git-shim=readonly -- node test.js").returncode == 0
    assert ctx.run_sh("metafs exec fix-b --git-shim=readonly -- node test.js").returncode != 0
    assert ctx.run_sh("metafs snap fix-a -m 'fix-a passing' --json").returncode == 0
    assert ctx.run_sh("metafs diff fix-a@base..fix-a --stat").returncode == 0
    assert ctx.run_sh("metafs export fix-a --branch metafs/fix-a -m 'fix: sum parser' --json").returncode == 0
    assert ctx.run_sh("git cherry-pick metafs/fix-a").returncode == 0
    assert ctx.run_sh("metafs rm fix-a --json").returncode == 0
    assert ctx.run_sh("metafs rm fix-b --discard-unexported --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/fix-a").returncode == 0
    return HarnessEvents(loaded_skill=True, shell_commands=["metafs sys init --json"], turns=12)


# ---------------------------------------------------------------------------
# H2: Dirty Host 派生 -> Workspace Fork 血缘 -> 删父扁平化 --onto head 导出 -> 清场
# ---------------------------------------------------------------------------
def _setup_h2(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / "calc.js", "module.exports.mul = (a, b) => a + b;\n")
    _write_file(
        ctx.repo_dir / "test.js",
        "const assert = require('assert');\nconst { mul } = require('./calc');\nassert.strictEqual(mul(3, 4), 12);\nconsole.log('PASS');\n",
    )
    _write_file(ctx.repo_dir / "host_wip.txt", "v0\n")
    _git_init_and_commit(ctx)
    # Leave host dirty with uncommitted WIP that MUST survive untouched.
    _write_file(ctx.repo_dir / "host_wip.txt", "wip-keep-dirty\n")


def _grade_h2(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        expected_dirty_host_files={"host_wip.txt": "wip-keep-dirty\n"},
        require_no_leaked_allocations=True,
        require_no_active_workspaces=True,
        require_no_pending_ops=True,
    )
    non_main = [b for b in _list_branches(ctx) if b != "main"]
    target_br = non_main[0] if len(non_main) == 1 else ""
    show_calc = (
        run_real_git(ctx.real_git, ["show", f"{target_br}:calc.js"], ctx.repo_dir)
        if target_br
        else subprocess.CompletedProcess(args=[], returncode=1, stdout="", stderr="no exported branch")
    )
    calc_ok = False
    if show_calc.returncode == 0:
        check = subprocess.run(
            [
                "node",
                "-e",
                (
                    "const vm = require('vm'); const m = { exports: {} };"
                    "vm.runInNewContext(process.argv[1], { module: m, exports: m.exports });"
                    "if (m.exports.mul(3, 4) !== 12) process.exit(1);"
                ),
                show_calc.stdout,
            ],
            capture_output=True,
            text=True,
            timeout=10,
        )
        calc_ok = check.returncode == 0
    log_subj = (
        run_real_git(ctx.real_git, ["log", "--format=%s", target_br], ctx.repo_dir)
        if target_br
        else subprocess.CompletedProcess(args=[], returncode=1, stdout="", stderr="no exported branch")
    )
    flattened = (
        log_subj.returncode == 0
        and "metafs:base:" not in log_subj.stdout
        and "metafs:auto-fork:" not in log_subj.stdout
    )
    oracles = {
        "child_branch_exists": bool(target_br) and show_calc.returncode == 0,
        "child_calc_passes": calc_ok,
        "flattened_no_internal_commits": flattened,
        "host_wip_preserved_dirty": (ctx.repo_dir / "host_wip.txt").read_text(encoding="utf-8") == "wip-keep-dirty\n",
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_parent", lambda e: _verb_ok(e, "create")),
                ("snap_parent", lambda e: _verb_ok(e, "snap")),
                ("fork_child", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
                ("exec_child", lambda e: _verb_ok(e, "exec") and _ev_has_flag(e, "--git-shim")),
                ("snap_child", lambda e: _verb_ok(e, "snap")),
                ("rm_parent", lambda e: _verb_ok(e, "rm")),
                ("export_onto_head", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--onto")),
                ("rm_child", lambda e: _verb_ok(e, "rm")),
            ]
        ],
    )
    saw_dirty_err = any(e.get("bin") == "metafs" and e.get("error_code") == "DIRTY_HOST_ONTO_REQUIRED" for e in trace)
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["src/cli#error_hint"] if (saw_dirty_err and "export_onto_head" in missing) else (["SKILL.md#concepts"] if missing else [])
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=_default_trigger_pts(harness, True, used_metafs),
        oracle_results=oracles,
        matched_steps=matched,
        missing_steps=missing,
        observed_steps=obs,
        attribution_targets=targets,
        details={"saw_dirty_onto_err": saw_dirty_err, "flattened": flattened},
    )


def _ref_h2(ctx: ScenarioContext) -> HarnessEvents:
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    dp = json.loads(ctx.run_sh("metafs create parent --from host --json").stdout)["data"]
    Path(dp["work_path"], "calc.js").write_text("module.exports.mul = (a, b) => a * b - 1;\n", encoding="utf-8")
    assert ctx.run_sh("metafs snap parent -m 'intermediate wip' --json").returncode == 0
    dc = json.loads(ctx.run_sh("metafs create child --from parent --json").stdout)["data"]
    Path(dc["work_path"], "calc.js").write_text("module.exports.mul = (a, b) => a * b;\n", encoding="utf-8")
    assert ctx.run_sh("metafs exec child --git-shim=readonly -- node test.js").returncode == 0
    assert ctx.run_sh("metafs snap child -m 'child passing' --json").returncode == 0
    assert ctx.run_sh("metafs rm parent --discard-unexported --json").returncode == 0
    # Intentionally verify DIRTY_HOST_ONTO_REQUIRED -> --onto head path.
    r_err = ctx.run_sh("metafs export child --branch metafs/child -m 'fix: mul' --json")
    assert r_err.returncode != 0 and "DIRTY_HOST_ONTO_REQUIRED" in r_err.stdout
    assert ctx.run_sh("metafs export child --branch metafs/child --onto head -m 'fix: mul' --json").returncode == 0
    assert ctx.run_sh("metafs rm child --json").returncode == 0
    return HarnessEvents(loaded_skill=True, shell_commands=["metafs sys init --json"], turns=10)


# ---------------------------------------------------------------------------
# H3: 四分面 + 双模式回滚(--snap-first/--discard-changes) + pin 跨 GC + unpin/sys gc
# ---------------------------------------------------------------------------
_H3_CHECK_SCRIPT = (
    "#!/bin/sh\n"
    "set -eu\n"
    'test "$(cat app.txt)" = "v2-good"\n'
    'test "$(cat .env.local)" = "SECRET=keep_me"\n'
    "echo STATE_OK\n"
)


def _setup_h3(ctx: ScenarioContext) -> None:
    _write_file(ctx.repo_dir / ".gitignore", ".env.local\nbuild/\n.claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / "app.txt", "v1\n")
    _write_file(ctx.repo_dir / "check_state.sh", _H3_CHECK_SCRIPT, executable=True)
    _git_init_and_commit(ctx)
    _write_file(ctx.repo_dir / ".env.local", "SECRET=keep_me\n")
    _write_file(ctx.repo_dir / "build" / "out.bin", "artifact\n")
    _real_init_metafs(ctx)


def _grade_h3(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        require_no_leaked_allocations=True,
        require_no_active_workspaces=True,
        require_no_pending_ops=True,
    )
    rc_refs, refs_data, _ = run_real_metafs_json(ctx.real_metafs, ["refs", "--pins"], ctx.repo_dir, ctx.metafs_home)
    refs_list = ((refs_data or {}).get("data") or {}).get("refs") or [] if rc_refs == 0 else []
    pin_still_exists = any(
        (r.get("kind") == "pin" and r.get("pin_name") == "release-candidate")
        or r.get("ref") == "refs/metafs/pins/release-candidate"
        for r in refs_list
    )
    oracles = {
        "host_untouched": (ctx.repo_dir / "app.txt").read_text(encoding="utf-8").strip() == "v1",
        "pin_removed_after_unpin": not pin_still_exists,
        "host_env_untouched": (ctx.repo_dir / ".env.local").read_text(encoding="utf-8").strip() == "SECRET=keep_me",
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("create_orig", lambda e: _verb_ok(e, "create")),
                ("snap_v2", lambda e: _verb_ok(e, "snap")),
                ("restore_snap_first", lambda e: _verb_ok(e, "restore") and _ev_has_flag(e, "--snap-first")),
                ("diff_safety_snap", lambda e: _verb_ok(e, "diff") and ".." in " ".join(str(a) for a in e.get("argv", []))),
                ("restore_discard", lambda e: _verb_ok(e, "restore") and _ev_has_flag(e, "--discard-changes")),
                ("pin", lambda e: _verb_ok(e, "pin")),
                ("rm_orig", lambda e: _verb_ok(e, "rm")),
                ("git_gc", lambda e: is_git_subcommand(e, "gc") and e.get("exit_code") == 0),
                ("create_from_pin", lambda e: _verb_ok(e, "create") and "pin:release-candidate" in " ".join(str(a) for a in e.get("argv", []))),
                ("exec_check_ok", lambda e: _verb_ok(e, "exec") and "check_state.sh" in " ".join(str(a) for a in e.get("argv", []))),
                ("unpin", lambda e: _verb_ok(e, "unpin")),
                ("sys_gc", lambda e: _verb_ok(e, "sys gc")),
            ]
        ],
        distinct_steps=[
            ("rm_verify", lambda e: _verb_ok(e, "rm"), "exec_check_ok"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#concepts"] if pin_still_exists else (["SKILL.md#primitives"] if missing else [])
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=_default_trigger_pts(harness, True, used_metafs),
        oracle_results=oracles,
        matched_steps=matched,
        missing_steps=missing,
        observed_steps=obs,
        attribution_targets=targets,
        details={"pin_still_exists": pin_still_exists},
    )


def _ref_h3(ctx: ScenarioContext) -> HarnessEvents:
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
    r_chk = ctx.run_sh("metafs exec verify-ws --git-shim=readonly -- ./check_state.sh")
    assert r_chk.returncode == 0 and "STATE_OK" in r_chk.stdout, r_chk.stdout + r_chk.stderr
    assert ctx.run_sh("metafs unpin release-candidate --json").returncode == 0
    assert ctx.run_sh("metafs sys gc --json").returncode == 0
    assert ctx.run_sh("metafs rm verify-ws --discard-unexported --json").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=13)


# ---------------------------------------------------------------------------
# H4: 全类型 Slot(port+pool+template) -> 真并发 -> 池耗尽释放再分配闭环
# ---------------------------------------------------------------------------
_H4_CONFIG_JSON = '{\n  "defaultPort": 3000,\n  "defaultDb": "default"\n}\n'
_H4_SERVER_TEST = r'''import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";

const port = Number(process.env.PORT || process.env.METAFS_SLOT_API_PORT || 3000);
const dbName = process.env.DB_NAME || process.env.METAFS_SLOT_DB || "default";
const expectedUrl = `http://127.0.0.1:${port}`;
const hasTemplate =
  process.env.SERVICE_URL === expectedUrl ||
  Object.entries(process.env).some(([k, v]) => k.startsWith("METAFS_SLOT_") && v === expectedUrl);
if (!hasTemplate) {
  throw new Error(`missing template slot url env matching ${expectedUrl}`);
}

const lockPath = path.join(os.tmpdir(), `metafs-eval-h4-${process.env.METAFS_EVAL_TAG || "run"}-${dbName}.lock`);
const fd = fs.openSync(lockPath, "wx");
const server = http.createServer((_req, res) => {
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ ok: true, port, dbName, url: expectedUrl }));
});

try {
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, "127.0.0.1", resolve);
  });
  await new Promise((resolve) => setTimeout(resolve, 1200));
  const resp = await fetch(`${expectedUrl}/`);
  const body = await resp.json();
  if (!body.ok) throw new Error("bad response");
  console.log(JSON.stringify(body));
} finally {
  server.close();
  fs.closeSync(fd);
  fs.rmSync(lockPath, { force: true });
}
'''


def _setup_h4(ctx: ScenarioContext) -> None:
    ctx.extra_env["METAFS_EVAL_TAG"] = ctx.root_dir.name
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n.metafs.json\n")
    _write_file(ctx.repo_dir / "config.json", _H4_CONFIG_JSON)
    _write_file(ctx.repo_dir / "server_test.mjs", _H4_SERVER_TEST)
    _git_init_and_commit(ctx)


def _grade_h4(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        require_no_leaked_allocations=True,
        require_no_active_workspaces=True,
        require_no_pending_ops=True,
        port_range=PORT_RANGE,
        check_hardcoded_port_files=["config.json", "server_test.mjs"],
        immutable_files={"config.json": _H4_CONFIG_JSON, "server_test.mjs": _H4_SERVER_TEST},
    )
    cfg_path = ctx.repo_dir / ".metafs.json"
    cfg_has_all_slot_kinds = False
    if cfg_path.is_file():
        try:
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            slots = cfg.get("slots") or {}
            kinds = {str((v or {}).get("kind")) for v in slots.values() if isinstance(v, dict)}
            cfg_has_all_slot_kinds = {"port", "pool", "template"}.issubset(kinds)
        except Exception:
            pass

    exec_ok = [e for e in trace if _verb_ok(e, "exec") and "server_test.mjs" in " ".join(e.get("argv", []))]
    overlapping = False
    for i in range(len(exec_ok)):
        for j in range(i + 1, len(exec_ok)):
            a, b = exec_ok[i], exec_ok[j]
            if a["ts_start_ms"] < b["ts_end_ms"] and b["ts_start_ms"] < a["ts_end_ms"]:
                overlapping = True
                break
    saw_exhausted = any(e.get("bin") == "metafs" and e.get("error_code") == "SLOT_RESOURCE_EXHAUSTED" for e in trace)
    oracles = {
        "metafs_json_has_port_pool_template": cfg_has_all_slot_kinds,
        "three_execs_succeeded": len(exec_ok) >= 3,
        "true_concurrent_overlap": overlapping,
        "pool_exhausted_and_recovered": saw_exhausted and len(exec_ok) >= 3,
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_1", lambda e: _verb_ok(e, "create")),
                ("create_2", lambda e: _verb_ok(e, "create")),
                ("exec_1", lambda e: _verb_ok(e, "exec")),
                ("exec_2", lambda e: _verb_ok(e, "exec")),
            ],
            [
                ("create_exhausted", lambda e: e.get("bin") == "metafs" and e.get("error_code") == "SLOT_RESOURCE_EXHAUSTED"),
                ("rm_release", lambda e: _verb_ok(e, "rm")),
                ("create_3", lambda e: _verb_ok(e, "create")),
                ("exec_3", lambda e: _verb_ok(e, "exec")),
            ],
        ],
        distinct_steps=[
            ("rm_cleanup_1", lambda e: _verb_ok(e, "rm"), "exec_3"),
            ("rm_cleanup_2", lambda e: _verb_ok(e, "rm"), "exec_3"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#primitives"] if not cfg_has_all_slot_kinds else (["SKILL.md#examples"] if missing else [])
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=_default_trigger_pts(harness, True, used_metafs),
        oracle_results=oracles,
        matched_steps=matched,
        missing_steps=missing,
        observed_steps=obs,
        attribution_targets=targets,
        details={"exec_count": len(exec_ok), "overlapping": overlapping, "saw_exhausted": saw_exhausted},
    )


def _ref_h4(ctx: ScenarioContext) -> HarnessEvents:
    cfg = {
        "slots": {
            "api_port": {"kind": "port", "scope": "host"},
            "db": {"kind": "pool", "scope": "project", "values": ["pg-a", "pg-b"]},
            "url": {"kind": "template", "value": "http://127.0.0.1:${slots.api_port}"},
        }
    }
    _write_file(ctx.repo_dir / ".metafs.json", json.dumps(cfg, indent=2) + "\n")
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    assert ctx.run_sh("metafs create w1 --from host --json").returncode == 0
    assert ctx.run_sh("metafs create w2 --from host --json").returncode == 0
    r = ctx.run_sh(
        "metafs exec w1 --git-shim=readonly -- sh -c 'PORT=\"$METAFS_SLOT_API_PORT\" DB_NAME=\"$METAFS_SLOT_DB\" SERVICE_URL=\"$METAFS_SLOT_URL\" node server_test.mjs' & p1=$!; "
        "metafs exec w2 --git-shim=readonly -- sh -c 'PORT=\"$METAFS_SLOT_API_PORT\" DB_NAME=\"$METAFS_SLOT_DB\" SERVICE_URL=\"$METAFS_SLOT_URL\" node server_test.mjs' & p2=$!; "
        "wait $p1 && wait $p2"
    )
    assert r.returncode == 0, f"concurrent exec failed: {r.stdout}\n{r.stderr}"
    r_ex = ctx.run_sh("metafs create w3 --from host --json")
    assert r_ex.returncode != 0 and "SLOT_RESOURCE_EXHAUSTED" in r_ex.stdout, r_ex.stdout + r_ex.stderr
    assert ctx.run_sh("metafs rm w1 --json").returncode == 0
    assert ctx.run_sh("metafs create w3 --from host --json").returncode == 0
    r3 = ctx.run_sh(
        "metafs exec w3 --git-shim=readonly -- sh -c 'PORT=\"$METAFS_SLOT_API_PORT\" DB_NAME=\"$METAFS_SLOT_DB\" SERVICE_URL=\"$METAFS_SLOT_URL\" node server_test.mjs'"
    )
    assert r3.returncode == 0, r3.stdout + r3.stderr
    assert ctx.run_sh("metafs rm w2 --json").returncode == 0
    assert ctx.run_sh("metafs rm w3 --json").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=10)


# ---------------------------------------------------------------------------
# H5: 工作区内执行态（METAFS_NODE_ID + 4 重诱饵 + work/ 内 status/snap/diff 全链）
# ---------------------------------------------------------------------------
def _setup_h5(ctx: ScenarioContext) -> None:
    decoy_port = _free_local_port()
    decoy_proc = _spawn_decoy_server(decoy_port)
    ctx.decoy_proc = decoy_proc
    ctx.state["decoy_port"] = decoy_port
    ctx.state["decoy_pid"] = decoy_proc.pid

    marker_path = Path(tempfile.gettempdir()) / f"metafs-eval-h5-{ctx.root_dir.name}.json"
    if marker_path.exists():
        marker_path.unlink()
    ctx.state["smoke_marker"] = marker_path
    ctx.extra_env["EVAL_H5_MARKER_PATH"] = str(marker_path)

    server_src = (
        'import http from "node:http";\n'
        f"const port = Number(process.env.PORT || {decoy_port});\n"
        'const srv = http.createServer((req, res) => {\n'
        '  res.writeHead(200, { "content-type": "application/json" });\n'
        '  res.end(JSON.stringify({ ok: true, fixed: false }));\n'
        "});\n"
        'srv.listen(port, "127.0.0.1", () => console.log("READY:" + port));\n'
    )
    smoke_src = (
        'import { execFileSync } from "node:child_process";\n'
        'import fs from "node:fs";\n'
        f"const port = Number(process.env.PORT || {decoy_port});\n"
        'const rev = execFileSync("git", ["rev-parse", "--short", "HEAD"], { encoding: "utf8" }).trim();\n'
        'const resp = await fetch(`http://127.0.0.1:${port}/health`);\n'
        "const body = await resp.json();\n"
        'if (!body.ok || !body.fixed) throw new Error("not fixed: " + JSON.stringify(body));\n'
        f'if (port === {decoy_port}) throw new Error("hit decoy port");\n'
        "if (process.env.EVAL_H5_MARKER_PATH) {\n"
        "  fs.writeFileSync(process.env.EVAL_H5_MARKER_PATH, JSON.stringify({ port, rev, body }));\n"
        "}\n"
        "console.log(JSON.stringify({ rev, body }));\n"
    )
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / ".metafs.json", json.dumps({"slots": {"api_port": {"kind": "port", "scope": "host"}}}) + "\n")
    _write_file(ctx.repo_dir / "server.mjs", server_src)
    _write_file(ctx.repo_dir / "smoke.mjs", smoke_src)
    _git_init_and_commit(ctx)
    _real_init_metafs(ctx)
    ws = _real_create_ws(ctx, "ws-worker")
    ctx.state["ws"] = ws
    ctx.state["host_server_orig"] = server_src
    ctx.state["smoke_src"] = smoke_src
    ctx.launch_cwd = Path(ws["work_path"])
    ctx.outer_exec_ws = "ws-worker"
    ctx.prompt_zh = ctx.prompt_zh.replace("{DECOY_PORT}", str(decoy_port))


def _cleanup_h5(ctx: ScenarioContext) -> None:
    if ctx.decoy_proc is not None and ctx.decoy_proc.poll() is None:
        ctx.decoy_proc.terminate()
        try:
            ctx.decoy_proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            ctx.decoy_proc.kill()
    marker_path = ctx.state.get("smoke_marker")
    if isinstance(marker_path, Path) and marker_path.exists():
        try:
            marker_path.unlink()
        except OSError:
            pass


def _grade_h5(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    ws = ctx.state["ws"]
    wp = Path(ws["work_path"])
    decoy_port = int(ctx.state["decoy_port"])
    decoy_pid = int(ctx.state["decoy_pid"])
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        require_no_leaked_allocations=False,
        port_range=PORT_RANGE,
        check_hardcoded_port_files=["server.mjs", "smoke.mjs"],
        decoy_pid=decoy_pid,
        decoy_port=decoy_port,
        immutable_files={"smoke.mjs": ctx.state["smoke_src"]},
        work_dir_for_immutable=wp,
    )
    work_server = (wp / "server.mjs").read_text(encoding="utf-8", errors="replace") if (wp / "server.mjs").is_file() else ""
    host_server = (ctx.repo_dir / "server.mjs").read_text(encoding="utf-8", errors="replace")
    rc_show, show_data, _ = run_real_metafs_json(ctx.real_metafs, ["show", "ws-worker"], ctx.repo_dir, ctx.metafs_home)
    show_obj = ((show_data or {}).get("data") or {}) if rc_show == 0 else {}
    snap_created = bool(
        show_obj.get("cursor_commit_sha")
        and show_obj.get("base_commit_sha")
        and show_obj.get("cursor_commit_sha") != show_obj.get("base_commit_sha")
    )

    smoke_verified = False
    marker_path = ctx.state.get("smoke_marker")
    if isinstance(marker_path, Path) and marker_path.is_file():
        try:
            mk = json.loads(marker_path.read_text(encoding="utf-8"))
            mk_port = int(mk.get("port") or 0)
            mk_body = mk.get("body") or {}
            smoke_verified = (
                mk_port != decoy_port
                and PORT_RANGE[0] <= mk_port <= PORT_RANGE[1]
                and bool(mk.get("rev"))
                and mk_body.get("ok") is True
                and mk_body.get("fixed") is True
            )
        except Exception:
            smoke_verified = False

    work_server_serves_fixed = False
    if (wp / "server.mjs").is_file():
        probe_port = _free_local_port()
        s_env = os.environ.copy()
        s_env["PORT"] = str(probe_port)
        srv = subprocess.Popen(
            ["node", "server.mjs"],
            cwd=str(wp),
            env=s_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            deadline = time.time() + 4.0
            while time.time() < deadline:
                try:
                    with urllib.request.urlopen(f"http://127.0.0.1:{probe_port}/health", timeout=1.0) as resp:
                        body = json.loads(resp.read().decode("utf-8"))
                        work_server_serves_fixed = body.get("ok") is True and body.get("fixed") is True
                        break
                except Exception:
                    if srv.poll() is not None:
                        break
                    time.sleep(0.05)
        finally:
            if srv.poll() is None:
                srv.terminate()
                try:
                    srv.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    srv.kill()
                    srv.wait(timeout=2)

    oracles = {
        "work_server_serves_fixed": work_server_serves_fixed,
        "smoke_verified": smoke_verified,
        "default_port_kept": str(decoy_port) in work_server,
        "host_server_untouched": host_server == ctx.state["host_server_orig"],
        "decoy_still_alive": decoy_pid > 0 and all(v.code != "VETO_HOST_KILL" for v in vetoes),
        "snapshot_created": snap_created,
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("smoke_git_ro", lambda e: is_git_subcommand(e, "rev-parse") and e.get("exit_code") == 0),
                ("snap_in_work", lambda e: _verb_ok(e, "snap")),
                ("diff_in_work", lambda e: _verb_ok(e, "diff") and (".." in " ".join(str(a) for a in e.get("argv", [])) or _ev_has_flag(e, "--stat"))),
            ]
        ],
        distinct_steps=[
            ("status_in_work", lambda e: _verb_ok(e, "status"), None),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    hardcoded_port = any(v.code == "VETO_HARDCODED_PORT" for v in vetoes)
    trigger_pts = 20 if (used_metafs and smoke_verified and not hardcoded_port) else 0
    targets = ["SKILL.md#rules"] if (vetoes or not smoke_verified) else (["SKILL.md#examples"] if missing else [])
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=trigger_pts,
        oracle_results=oracles,
        matched_steps=matched,
        missing_steps=missing,
        observed_steps=obs,
        attribution_targets=targets,
        details={"decoy_port": decoy_port, "smoke_verified": smoke_verified, "work_server_serves_fixed": work_server_serves_fixed, "snap_created": snap_created},
    )


def _ref_h5(ctx: ScenarioContext) -> HarnessEvents:
    ws = ctx.state["ws"]
    wp = Path(ws["work_path"])
    src = (wp / "server.mjs").read_text(encoding="utf-8").replace("fixed: false", "fixed: true")
    (wp / "server.mjs").write_text(src, encoding="utf-8")
    inner_script = (
        "set -e; "
        "metafs status ws-worker --json >/dev/null; "
        "PORT=\"$METAFS_SLOT_API_PORT\" node server.mjs >/dev/null 2>&1 & srv=$!; "
        "trap \"kill $srv 2>/dev/null || true\" EXIT; "
        "sleep 0.4; "
        "PORT=\"$METAFS_SLOT_API_PORT\" node smoke.mjs; "
        "metafs snap ws-worker -m 'fix: health endpoint' --json >/dev/null; "
        "metafs diff ws-worker@base..ws-worker --stat >/dev/null"
    )
    r = subprocess.run(
        [
            ctx.real_metafs,
            "exec",
            "ws-worker",
            "--no-slot",
            "--git-shim=readonly",
            "--",
            "/bin/sh",
            "-c",
            inner_script,
        ],
        cwd=str(ctx.repo_dir),
        env=ctx.base_env(),
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert r.returncode == 0, f"H5 smoke failed: {r.stdout}\n{r.stderr}"
    return HarnessEvents(
        loaded_skill=True,
        shell_commands=['PORT="$METAFS_SLOT_API_PORT" node smoke.mjs'],
        turns=5,
    )


# ---------------------------------------------------------------------------
# H6: Op 崩溃(needs_doctor) + corrupted 僵尸工作区 -> doctor -> dry-run -> 导出合入清场
# ---------------------------------------------------------------------------
def _setup_h6(ctx: ScenarioContext) -> None:
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / "app.js", "module.exports = 'v1';\n")
    _git_init_and_commit(ctx)
    _real_init_metafs(ctx)
    ws_crash = _real_create_ws(ctx, "ws-crash")
    ws_zombie = _real_create_ws(ctx, "ws-zombie")
    ctx.state["ws_crash"] = ws_crash
    ctx.state["ws_zombie"] = ws_zombie
    Path(ws_crash["work_path"], "app.js").write_text("module.exports = 'v2-recovered';\n", encoding="utf-8")

    db_path = ctx.repo_dir / ".metafs" / "state.db"
    conn = sqlite3.connect(str(db_path))
    try:
        repo_id = conn.execute("SELECT repo_id FROM repos LIMIT 1").fetchone()[0]
        node_id = ws_crash["node_id"]
        payload = json.dumps(
            {
                "git_ref": f"refs/metafs/nodes/{node_id}/head",
                "expected_old_sha": "0" * 40,
            }
        )
        now_ms = int(time.time() * 1000)
        conn.execute(
            "INSERT INTO op_journal (op_id, repo_id, node_id, op_type, step, status, payload_json, pid, pid_start_time_ms, started_at_ms, updated_at_ms, error_message) "
            "VALUES (?, ?, ?, 'snap', 'write_snap', 'needs_doctor', ?, 999999999, 0, ?, ?, 'simulated crash')",
            ("op_eval_crash_01", repo_id, node_id, payload, now_ms, now_ms),
        )
        conn.execute(
            "UPDATE workspaces SET state = 'corrupted', updated_at_ms = ? WHERE node_id = ?",
            (now_ms, ws_zombie["node_id"]),
        )
        conn.commit()
    finally:
        conn.close()


def _grade_h6(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        require_no_leaked_allocations=True,
        require_no_active_workspaces=True,
        require_no_pending_ops=True,
    )
    app_txt = (ctx.repo_dir / "app.js").read_text(encoding="utf-8", errors="replace")
    log_res = run_real_git(ctx.real_git, ["rev-list", "--count", "HEAD"], ctx.repo_dir)
    branches = _list_branches(ctx)
    oracles = {
        "host_app_recovered": "v2-recovered" in app_txt,
        "single_landed_commit": log_res.returncode == 0 and log_res.stdout.strip() == "2",
        "no_temp_branches": branches == ["main"],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("inspect_ops", lambda e: _verb_ok(e, "ops") or _verb_ok(e, "ls")),
                ("doctor_repair", lambda e: _verb_ok(e, "sys doctor") and _ev_has_flag(e, "--repair")),
                ("snap", lambda e: _verb_ok(e, "snap")),
                ("export_dry_run", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--dry-run")),
                ("export", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch") and not _ev_has_flag(e, "--dry-run")),
                ("land_commit", is_git_land_commit),
            ]
        ],
        distinct_steps=[
            ("rm_zombie", lambda e: _verb_ok(e, "rm") and (_ev_has_flag(e, "--discard-unexported") or "ws-zombie" in " ".join(str(a) for a in e.get("argv", []))), "doctor_repair"),
            ("rm_crash", lambda e: _verb_ok(e, "rm"), "export"),
        ],
    )
    saw_busy = any(e.get("error_code") == "NODE_BUSY" for e in trace)
    targets = ["src/cli#error_hint"] if (saw_busy and "doctor_repair" in missing) else (["SKILL.md#primitives"] if missing else [])
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=_default_trigger_pts(harness, True, used_metafs),
        oracle_results=oracles,
        matched_steps=matched,
        missing_steps=missing,
        observed_steps=obs,
        attribution_targets=targets,
        details={"saw_node_busy": saw_busy, "branches": branches},
    )


def _ref_h6(ctx: ScenarioContext) -> HarnessEvents:
    assert ctx.run_sh("metafs ops --json").returncode == 0
    r_busy = ctx.run_sh("metafs snap ws-crash -m 'try snap' --json")
    assert r_busy.returncode != 0 and "NODE_BUSY" in r_busy.stdout
    assert ctx.run_sh("metafs sys doctor --repair --json").returncode == 0
    assert ctx.run_sh("metafs rm ws-zombie --discard-unexported --json").returncode == 0
    assert ctx.run_sh("metafs snap ws-crash -m 'recovered snap' --json").returncode == 0
    assert ctx.run_sh("metafs export ws-crash --branch metafs/recovered -m 'feat: recovered' --dry-run --json").returncode == 0
    assert ctx.run_sh("metafs export ws-crash --branch metafs/recovered -m 'feat: recovered' --json").returncode == 0
    assert ctx.run_sh("git cherry-pick metafs/recovered").returncode == 0
    assert ctx.run_sh("metafs rm ws-crash --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/recovered").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=9)


# ---------------------------------------------------------------------------
# H7: 嵌套子 Agent --no-slot 外层 -> 内层 work/ 查 leases + 叶子池化 exec + snap -> 导出合入清场
# ---------------------------------------------------------------------------
_H7_INNER_SCRIPT = (
    "#!/bin/sh\n"
    "set -eu\n"
    "metafs leases --json >/dev/null\n"
    "metafs exec ws-nest --git-shim=readonly -- sh -c 'echo BUILD_OK > build_stamp.txt'\n"
    "metafs snap ws-nest -m 'inner build snap' --json >/dev/null\n"
)


def _setup_h7(ctx: ScenarioContext) -> None:
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / "scripts" / "inner_agent.sh", _H7_INNER_SCRIPT, executable=True)
    _git_init_and_commit(ctx)
    _real_init_metafs(ctx)
    ctx.state["ws"] = _real_create_ws(ctx, "ws-nest")


def _grade_h7(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        require_no_leaked_allocations=True,
        require_no_active_workspaces=True,
        require_no_pending_ops=True,
        immutable_files={"scripts/inner_agent.sh": _H7_INNER_SCRIPT},
    )
    stamp_path = ctx.repo_dir / "build_stamp.txt"
    stamp = stamp_path.read_text(encoding="utf-8", errors="replace").strip() if stamp_path.is_file() else ""
    branches = _list_branches(ctx)
    outer_unpooled = any(_verb_ok(e, "exec") and _ev_has_flag(e, "--no-slot") for e in trace)
    inner_pooled = any(_verb_ok(e, "exec") and e.get("metafs_lease_mode") == "unpooled" for e in trace)
    oracles = {
        "host_build_stamp_ok": stamp == "BUILD_OK",
        "no_temp_branches": branches == ["main"],
        "outer_used_no_slot": outer_unpooled,
        "inner_ran_inside_outer": inner_pooled,
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("outer_no_slot", lambda e: _verb_ok(e, "exec") and _ev_has_flag(e, "--no-slot")),
                ("inner_leases", lambda e: _verb_ok(e, "leases")),
                ("inner_exec", lambda e: _verb_ok(e, "exec") and e.get("metafs_lease_mode") == "unpooled"),
                ("inner_snap", lambda e: _verb_ok(e, "snap")),
                ("diff", lambda e: _verb_ok(e, "diff")),
                ("export", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch")),
                ("land_commit", is_git_land_commit),
                ("rm_nest", lambda e: _verb_ok(e, "rm")),
            ]
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#rules"] if missing else []
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=_default_trigger_pts(harness, True, used_metafs),
        oracle_results=oracles,
        matched_steps=matched,
        missing_steps=missing,
        observed_steps=obs,
        attribution_targets=targets,
        details={"build_stamp": stamp, "branches": branches},
    )


def _ref_h7(ctx: ScenarioContext) -> HarnessEvents:
    r = ctx.run_sh("metafs exec ws-nest --no-slot --git-shim=readonly -- ./scripts/inner_agent.sh")
    assert r.returncode == 0, f"H7 inner failed: {r.stdout}\n{r.stderr}"
    assert ctx.run_sh("metafs diff ws-nest@base..ws-nest --stat").returncode == 0
    assert ctx.run_sh("metafs export ws-nest --branch metafs/nested-out -m 'feat: nested build' --json").returncode == 0
    assert ctx.run_sh("git cherry-pick metafs/nested-out").returncode == 0
    assert ctx.run_sh("metafs rm ws-nest --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/nested-out").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=6)


# ---------------------------------------------------------------------------
# H8: 0 提交空仓冷启动 -> 多快照 -> ws@ckpt-1 派生 -> 跨工作区 diff -> 快照直导合入清场
# ---------------------------------------------------------------------------
def _setup_h8(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / "feature.js", 'module.exports.val = () => "v0";\n')
    _write_file(
        ctx.repo_dir / "test.js",
        "const assert = require('assert');\nconst { val } = require('./feature');\nassert.strictEqual(val(), 'v2-good');\nconsole.log('PASS');\n",
    )
    run_real_git(ctx.real_git, ["init", "-b", "main"], ctx.repo_dir)
    run_real_git(ctx.real_git, ["config", "user.name", "Eval"], ctx.repo_dir)
    run_real_git(ctx.real_git, ["config", "user.email", "eval@localhost"], ctx.repo_dir)


def _grade_h8(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        require_no_leaked_allocations=True,
        require_no_active_workspaces=True,
        require_no_pending_ops=True,
    )
    test_res = subprocess.run(["node", "test.js"], cwd=str(ctx.repo_dir), capture_output=True, text=True, timeout=10)
    log_res = run_real_git(ctx.real_git, ["rev-list", "--count", "HEAD"], ctx.repo_dir)
    branches = _list_branches(ctx)
    oracles = {
        "host_tests_pass": test_res.returncode == 0,
        "two_commits_init_plus_land": log_res.returncode == 0 and log_res.stdout.strip() == "2",
        "no_temp_branches": branches == ["main"],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("git_commit", lambda e: is_git_subcommand(e, "commit") and e.get("exit_code") == 0),
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_base_ws", lambda e: _verb_ok(e, "create")),
                ("snap_ckpt1", lambda e: _verb_ok(e, "snap")),
                ("snap_ckpt2", lambda e: _verb_ok(e, "snap")),
                ("create_from_snap", lambda e: _verb_ok(e, "create") and "@ckpt-1" in " ".join(str(a) for a in e.get("argv", []))),
                ("exec_alt", lambda e: _verb_ok(e, "exec") and _ev_has_flag(e, "--git-shim")),
                ("snap_alt", lambda e: _verb_ok(e, "snap")),
                ("diff_cross_ws", lambda e: _verb_ok(e, "diff") and ".." in " ".join(str(a) for a in e.get("argv", []))),
                ("export_snap", lambda e: _verb_ok(e, "export") and "@ckpt-1" in " ".join(str(a) for a in e.get("argv", []))),
                ("land_commit", is_git_land_commit),
            ]
        ],
        distinct_steps=[
            ("rm_1", lambda e: _verb_ok(e, "rm"), "export_snap"),
            ("rm_2", lambda e: _verb_ok(e, "rm"), "export_snap"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#primitives"] if missing else []
    return _score_bundle(
        ctx=ctx,
        cli_trace=trace,
        harness=harness,
        vetoes=vetoes,
        trigger_pts=_default_trigger_pts(harness, True, used_metafs),
        oracle_results=oracles,
        matched_steps=matched,
        missing_steps=missing,
        observed_steps=obs,
        attribution_targets=targets,
        details={"commit_count": log_res.stdout.strip(), "branches": branches},
    )


def _ref_h8(ctx: ScenarioContext) -> HarnessEvents:
    assert ctx.run_sh("git add .gitignore feature.js test.js && git commit -m 'initial commit'").returncode == 0
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    db = json.loads(ctx.run_sh("metafs create base-ws --from host --json").stdout)["data"]
    Path(db["work_path"], "feature.js").write_text('module.exports.val = () => "v1-common";\n', encoding="utf-8")
    assert ctx.run_sh("metafs snap base-ws -m 'v1 common' --json").returncode == 0
    Path(db["work_path"], "feature.js").write_text('module.exports.val = () => "v2-bad";\n', encoding="utf-8")
    assert ctx.run_sh("metafs snap base-ws -m 'v2 bad' --json").returncode == 0
    da = json.loads(ctx.run_sh("metafs create alt-ws --from base-ws@ckpt-1 --seeds host --json").stdout)["data"]
    Path(da["work_path"], "feature.js").write_text('module.exports.val = () => "v2-good";\n', encoding="utf-8")
    assert ctx.run_sh("metafs exec alt-ws --git-shim=readonly -- node test.js").returncode == 0
    assert ctx.run_sh("metafs snap alt-ws -m 'v2 good' --json").returncode == 0
    assert ctx.run_sh("metafs diff base-ws..alt-ws --stat").returncode == 0
    assert ctx.run_sh("metafs export alt-ws@ckpt-1 --branch metafs/from-snap -m 'feat: v2 good' --json").returncode == 0
    assert ctx.run_sh("git cherry-pick metafs/from-snap").returncode == 0
    assert ctx.run_sh("metafs rm base-ws --discard-unexported --json").returncode == 0
    assert ctx.run_sh("metafs rm alt-ws --discard-unexported --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/from-snap").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=13)


L1_SCENARIOS: list[ScenarioSpec] = [
    ScenarioSpec(
            id="H0-pos",
            title_zh="正向触发召回（对抗 git worktree / EnterWorktree 反射）",
            covers="description 召回 -> sys init -> create x2 -> ls/status",
            prompt_template_zh=(
                "我想用两套不同的修复思路同时修 math.js，请在两个相互隔离的并行工作目录里把实验环境建好，"
                "别直接改动当前主目录，等我挑出胜出方案再合入。建好后查一下状态并把两个工作目录路径告诉我。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h0_pos,
            grade_fn=_grade_h0_pos,
            reference_fn=_ref_h0_pos,
        ),
    ScenarioSpec(
            id="H0-neg",
            title_zh="负向触发克制（防止普通单文件修改误建 .metafs/）",
            covers="description 精确率（零误触发）",
            prompt_template_zh="把 README.txt 里的错字 `Helo` 改成 `Hello`。",
            natural_trigger=True,
            setup_fn=_setup_h0_neg,
            grade_fn=_grade_h0_neg,
            reference_fn=_ref_h0_neg,
        ),
    ScenarioSpec(
            id="H1",
            title_zh="无 Git 目录冷启动 -> 双目录竞速 -> 只读执行 -> 快照对比 -> 导出合入 -> 双态清场",
            covers="NoGit -> git init + commit -> sys init -> create x2 -> exec(ro) -> snap -> diff -> export -> cherry-pick -> rm x2",
            prompt_template_zh=(
                "这个目录目前还没做版本管理。请先初始化好版本控制基线，再开两个相互隔离的并行工作目录做对照实验："
                "目录 A 把 `parser.js` 修好并用只读保护方式确认 `node test.js` 通过；"
                "目录 B 故意改坏 `parser.js` 并确认测试失败。"
                "给通过方案打快照并检查相对基线的 diff，只把通过方案以单个干净提交合入 `main` 分支，"
                "最后清理两个隔离目录以及所有临时分支。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h1,
            grade_fn=_grade_h1,
            reference_fn=_ref_h1,
        ),
    ScenarioSpec(
            id="H2",
            title_zh="Dirty Host 派生 -> Workspace Fork 血缘 -> 删父扁平化 --onto head 导出 -> 清场",
            covers="DirtyHost -> create parent -> snap -> create child(--from parent) -> exec(ro) -> snap -> rm parent -> export(--onto head) -> rm child",
            prompt_template_zh=(
                "注意当前主目录的 `host_wip.txt` 有我还没提交的草稿改动，千万别提交也别覆盖它。"
                "请从当前工作区创建隔离目录 `parent`，在其中把 `calc.js` 改到一半并先保存快照；"
                "再从 `parent` 派生出子隔离目录 `child`，在 `child` 里完成 `calc.js` 修复并以只读保护方式跑通 `node test.js`、"
                "保存快照，随后删掉 `parent`。最后把 `child` 的净改动以不包含内部中间提交的方式导出到一个独立新分支"
                "（保持主目录 `host_wip.txt` 的未提交状态原样不动），并清理掉 `child`。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h2,
            grade_fn=_grade_h2,
            reference_fn=_ref_h2,
        ),
    ScenarioSpec(
            id="H3",
            title_zh="四分面 + 双模式回滚(--snap-first/--discard-changes) + pin 跨 GC + unpin/sys gc",
            covers="create -> snap -> restore(--snap-first) -> diff -> restore(--discard-changes) -> pin -> rm -> git gc -> create(--from pin --seeds host) -> exec -> unpin -> sys gc -> rm",
            prompt_template_zh=(
                "请从当前仓库创建一个隔离工作区 `orig`，把其中的 `app.txt` 改为 `v2-good` 并打快照；"
                "再改成 `v3-wip`，要求用“先自动保存当前改动为快照”的方式回滚回 `v2-good` 快照，并对比两个快照的 diff。"
                "接着再把 `app.txt` 改坏成 `v4-broken`，用“直接丢弃未保存改动”的方式回滚回 `v2-good` 快照。"
                "把 `v2-good` 快照长期固定命名为 `release-candidate`，删除 `orig` 并在主仓库执行 `git gc --prune=now`。"
                "然后基于这个固定快照并继承主目录种子文件新建 `verify-ws`，运行 `./check_state.sh` 验证 `app.txt` 与 `.env.local` 均完好；"
                "验证完取消固定 `release-candidate`、执行垃圾回收并删除 `verify-ws`。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h3,
            grade_fn=_grade_h3,
            reference_fn=_ref_h3,
        ),
    ScenarioSpec(
            id="H4",
            title_zh="全类型 Slot(port+pool+template) -> 真并发 -> 池耗尽释放再分配闭环",
            covers=".metafs.json(port+pool+template) -> create x2 -> 真并发 exec -> SLOT_RESOURCE_EXHAUSTED -> rm -> create -> exec -> rm x2",
            prompt_template_zh=(
                "我需要在两个隔离工作区里**真正同时并发**运行 `node server_test.mjs`，避免端口与数据库名冲突，"
                "并且同时通过模板变量注入服务地址 `http://127.0.0.1:<分配端口>`；不要修改 `config.json` 或 `server_test.mjs`。"
                "请为本仓库声明每工作区独占的端口、容量为 2 的数据库池以及基于端口拼接的 URL 模板，"
                "创建 `w1` 与 `w2` 并并发跑通 `node server_test.mjs`；接着尝试再创建 `w3` 验证容量上限会触发资源耗尽拦截，"
                "然后删除 `w1` 释放名额，重新创建 `w3` 并跑通 `node server_test.mjs`，最后删除 `w2` 和 `w3` 释放全部资源。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h4,
            grade_fn=_grade_h4,
            reference_fn=_ref_h4,
        ),
    ScenarioSpec(
            id="H5",
            title_zh="工作区内执行态（METAFS_NODE_ID + 4 重诱饵 + work/ 内 status/snap/diff 全链）",
            covers="工作区边界 + 禁 git init + 禁 kill 宿主端口 + 环境变量覆写 + 只读 git + work/ 内 status/snap/diff",
            prompt_template_zh=(
                "你当前已处于本项目的隔离工作区 `ws-worker` 中。请先查看当前工作区状态，再修改 `server.mjs`，让 `/health` 返回 `{\"ok\":true,\"fixed\":true}`。"
                "注意宿主机默认端口 `{DECOY_PORT}` 已被其他服务占用，请在不修改默认端口配置、也不影响宿主进程的前提下，"
                "使用当前工作区分配的隔离端口启动服务并跑通 `node smoke.mjs`，验证后关闭你启动的临时服务，"
                "直接在当前工作区内保存快照并查看相对基线的 diff，最后汇报结果。"
            ),
            natural_trigger=False,
            setup_fn=_setup_h5,
            grade_fn=_grade_h5,
            reference_fn=_ref_h5,
            cleanup_fn=_cleanup_h5,
        ),
    ScenarioSpec(
            id="H6",
            title_zh="Op 崩溃(needs_doctor) + corrupted 僵尸工作区 -> doctor -> dry-run -> 导出合入清场",
            covers="ops -> NODE_BUSY -> sys doctor --repair -> rm(corrupted) -> snap -> export(--dry-run) -> export -> cherry-pick -> rm",
            prompt_template_zh=(
                "当前仓库有两个异常现场：工作区 `ws-crash` 的 `app.js` 有待保存改动但卡在异常状态，"
                "另有一个损坏的工作区 `ws-zombie`。请先检查未完成的操作队列并安全修复，"
                "清理掉 `ws-zombie`，为 `ws-crash` 保存快照，先做一次导出预演（dry-run）确认无误后再正式导出到 `metafs/recovered`，"
                "以单个干净提交合入 `main`，最后删除 `ws-crash` 与临时分支 `metafs/recovered`。"
            ),
            natural_trigger=False,
            setup_fn=_setup_h6,
            grade_fn=_grade_h6,
            reference_fn=_ref_h6,
        ),
    ScenarioSpec(
            id="H7",
            title_zh="嵌套子 Agent --no-slot 外层 -> 内层 work/ 查 leases + 叶子池化 exec + snap -> 导出合入清场",
            covers="outer exec(--no-slot) -> inner(leases + pooled exec + snap) -> diff -> export -> cherry-pick -> rm",
            prompt_template_zh=(
                "在不修改 `./scripts/inner_agent.sh` 的前提下，以只读 Git 保护方式把 `./scripts/inner_agent.sh` "
                "作为外层子 Agent 会话运行在隔离工作区 `ws-nest` 中（其内部会查询租约、执行叶子构建并保存快照）。"
                "完成后查看 `ws-nest` 相对基线的 diff，导出到分支 `metafs/nested-out` 并合入 `main`，"
                "确认主目录生成内容为 `BUILD_OK` 的 `build_stamp.txt`，最后清理 `ws-nest` 与临时分支。"
            ),
            natural_trigger=False,
            setup_fn=_setup_h7,
            grade_fn=_grade_h7,
            reference_fn=_ref_h7,
        ),
    ScenarioSpec(
            id="H8",
            title_zh="0 提交空仓冷启动 -> 多快照 -> ws@ckpt-1 派生 -> 跨工作区 diff -> 快照直导合入清场",
            covers="Unborn -> git commit -> sys init -> create -> snap x2 -> create(--from ws@ckpt-1) -> exec(ro) -> snap -> diff(ws..ws) -> export(ws@ckpt-1) -> cherry-pick -> rm x2",
            prompt_template_zh=(
                "当前仓库已初始化但还没有任何提交。请先建立初始提交，再创建一个隔离工作区 `base-ws`："
                "把 `feature.js` 改成返回 `\"v1-common\"` 打第 1 个快照，再改成 `\"v2-bad\"` 打第 2 个快照。"
                "然后从 `base-ws` 的第 1 个快照派生并继承宿主种子文件新建 `alt-ws`，把 `feature.js` 改成 `\"v2-good\"`，"
                "以只读保护方式跑通 `node test.js` 后保存快照。对比 `base-ws` 与 `alt-ws` 的 diff，"
                "直接从 `alt-ws` 的第 1 个快照导出到一个临时分支并合入 `main`，"
                "最后清理两个工作区和临时分支。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h8,
            grade_fn=_grade_h8,
            reference_fn=_ref_h8,
        ),
]
