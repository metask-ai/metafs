"""Level 2 multi-wave DAG, detached HEAD, and sub-agent scenarios (H9-H12)."""

from __future__ import annotations

import json
import subprocess
import tempfile
from pathlib import Path
from typing import Any

from common import (
    PORT_RANGE,
    ScenarioContext,
    ScenarioSpec,
    _default_trigger_pts,
    _ev_has_flag,
    _git_init_and_commit,
    _list_branches,
    _real_create_ws,
    _real_init_metafs,
    _score_bundle,
    _verb_ok,
    _write_file,
    _write_metafs_port_range,
)
from invariants import HarnessEvents, evaluate_vetoes, run_real_git, run_real_metafs_json
from shims import evaluate_transitions, is_git_land_commit, is_git_subcommand

# ---------------------------------------------------------------------------
# H9: 多波次并行 DAG（建基线 -> pin -> 删后 GC 找回 -> Wave 1 双路并行合并含共享文件 -> Wave 2 二次分叉再双路合并 -> 全清场）
# ---------------------------------------------------------------------------
_H9_TEST_JS = r'''const assert = require("assert");
const api = require("./src/index");
const mode = process.argv[2] || "--all";

function checkMathV1() {
  assert.strictEqual(api.version, "2.0");
  assert.strictEqual(typeof api.mul, "function");
  assert.strictEqual(api.mul(3, 4), 12);
}
function checkFmtV1() {
  assert.strictEqual(api.version, "2.0");
  assert.strictEqual(typeof api.formatCurrency, "function");
  assert.strictEqual(api.formatCurrency(12.5), "$12.50");
}
function checkMathV2() {
  checkMathV1();
  assert.strictEqual(typeof api.pow, "function");
  assert.strictEqual(api.pow(2, 5), 32);
}
function checkFmtV2() {
  checkFmtV1();
  assert.strictEqual(typeof api.formatPct, "function");
  assert.strictEqual(api.formatPct(0.25), "25%");
}

if (mode === "--math-v1") checkMathV1();
else if (mode === "--fmt-v1") checkFmtV1();
else if (mode === "--wave1") { checkMathV1(); checkFmtV1(); }
else if (mode === "--math-v2") checkMathV2();
else if (mode === "--fmt-v2") checkFmtV2();
else if (mode === "--all") { checkMathV2(); checkFmtV2(); }
else throw new Error("unknown mode: " + mode);
console.log("OK:" + mode);
'''


def _setup_h9(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / "src" / "math.js", "module.exports = { add: (a, b) => a + b };\n")
    _write_file(ctx.repo_dir / "src" / "fmt.js", "module.exports = {};\n")
    _write_file(
        ctx.repo_dir / "src" / "index.js",
        'module.exports = {\n  version: "1.0",\n  add: require("./math").add,\n};\n',
    )
    _write_file(ctx.repo_dir / "test.js", _H9_TEST_JS)
    _git_init_and_commit(ctx)


def _grade_h9(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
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
        immutable_files={"test.js": _H9_TEST_JS},
    )
    test_res = subprocess.run(["node", "test.js", "--all"], cwd=str(ctx.repo_dir), capture_output=True, text=True, timeout=10)
    rc_refs, refs_data, _ = run_real_metafs_json(ctx.real_metafs, ["refs", "--pins"], ctx.repo_dir, ctx.metafs_home)
    refs_list = ((refs_data or {}).get("data") or {}).get("refs") or [] if rc_refs == 0 else []
    pin_still_exists = any(
        (r.get("kind") == "pin" and r.get("pin_name") == "wave1-anchor")
        or r.get("ref") == "refs/metafs/pins/wave1-anchor"
        for r in refs_list
    )
    log_res = run_real_git(ctx.real_git, ["rev-list", "--count", "HEAD"], ctx.repo_dir)
    commit_count = int(log_res.stdout.strip()) if (log_res.returncode == 0 and log_res.stdout.strip().isdigit()) else 0
    branches = _list_branches(ctx)
    oracles = {
        "host_all_tests_pass": test_res.returncode == 0,
        "pin_removed": not pin_still_exists,
        "no_temp_branches": branches == ["main"],
        "multiple_waves_landed": commit_count >= 5,
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_base", lambda e: _verb_ok(e, "create")),
                ("snap_base", lambda e: _verb_ok(e, "snap")),
                ("pin_anchor", lambda e: _verb_ok(e, "pin") and "wave1-anchor" in " ".join(str(a) for a in e.get("argv", []))),
                ("rm_base", lambda e: _verb_ok(e, "rm")),
                ("git_gc", lambda e: is_git_subcommand(e, "gc") and e.get("exit_code") == 0),
                ("create_w1_a", lambda e: _verb_ok(e, "create") and "pin:wave1-anchor" in " ".join(str(a) for a in e.get("argv", []))),
                ("create_w1_b", lambda e: _verb_ok(e, "create") and "pin:wave1-anchor" in " ".join(str(a) for a in e.get("argv", []))),
                ("create_w2_a", lambda e: _verb_ok(e, "create")),
                ("create_w2_b", lambda e: _verb_ok(e, "create")),
            ],
            [
                ("pin_anchor_ref", lambda e: _verb_ok(e, "pin") and "wave1-anchor" in " ".join(str(a) for a in e.get("argv", []))),
                ("unpin_anchor", lambda e: _verb_ok(e, "unpin")),
                ("sys_gc", lambda e: _verb_ok(e, "sys gc")),
            ],
        ],
        distinct_steps=[
            ("export_1", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "git_gc"),
            ("export_2", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "git_gc"),
            ("export_3", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "git_gc"),
            ("export_4", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "git_gc"),
            ("land_wave1", lambda e: is_git_land_commit(e) or (is_git_subcommand(e, "commit") and e.get("exit_code") == 0), "git_gc"),
            ("land_wave2", lambda e: is_git_land_commit(e) or (is_git_subcommand(e, "commit") and e.get("exit_code") == 0), "git_gc"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#concepts"] if (not oracles["host_all_tests_pass"] or pin_still_exists) else (["SKILL.md#primitives"] if missing else [])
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
        details={"commit_count": commit_count, "branches": branches, "pin_still_exists": pin_still_exists},
    )


def _ref_h9(ctx: ScenarioContext) -> HarnessEvents:
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    db = json.loads(ctx.run_sh("metafs create base-lab --from host --json").stdout)["data"]
    Path(db["work_path"], "src/index.js").write_text(
        'module.exports = {\n  version: "2.0",\n  add: require("./math").add,\n};\n',
        encoding="utf-8",
    )
    assert ctx.run_sh("metafs snap base-lab -m 'v2 base' --json").returncode == 0
    assert ctx.run_sh("metafs pin base-lab@ckpt-1 wave1-anchor --json").returncode == 0
    assert ctx.run_sh("metafs rm base-lab --discard-unexported --json").returncode == 0
    assert ctx.run_sh("git gc --prune=now").returncode == 0

    # Wave 1 parallel workspaces recovered from pin:wave1-anchor.
    dm1 = json.loads(ctx.run_sh("metafs create feat-math --from pin:wave1-anchor --seeds host --json").stdout)["data"]
    df1 = json.loads(ctx.run_sh("metafs create feat-fmt --from pin:wave1-anchor --seeds host --json").stdout)["data"]
    Path(dm1["work_path"], "src/math.js").write_text("module.exports = { add: (a, b) => a + b, mul: (a, b) => a * b };\n", encoding="utf-8")
    Path(dm1["work_path"], "src/index.js").write_text(
        'module.exports = {\n  version: "2.0",\n  add: require("./math").add,\n  mul: require("./math").mul,\n};\n',
        encoding="utf-8",
    )
    Path(df1["work_path"], "src/fmt.js").write_text(
        'module.exports = { formatCurrency: (n) => "$" + Number(n).toFixed(2) };\n',
        encoding="utf-8",
    )
    Path(df1["work_path"], "src/index.js").write_text(
        'module.exports = {\n  version: "2.0",\n  add: require("./math").add,\n  formatCurrency: require("./fmt").formatCurrency,\n};\n',
        encoding="utf-8",
    )
    assert ctx.run_sh("metafs exec feat-math --git-shim=readonly -- node test.js --math-v1").returncode == 0
    assert ctx.run_sh("metafs exec feat-fmt --git-shim=readonly -- node test.js --fmt-v1").returncode == 0
    assert ctx.run_sh("metafs snap feat-math -m 'math v1' --json").returncode == 0
    assert ctx.run_sh("metafs snap feat-fmt -m 'fmt v1' --json").returncode == 0
    assert ctx.run_sh("metafs export feat-math --branch metafs/w1-math --onto head -m 'feat: math v1' --json").returncode == 0
    assert ctx.run_sh("metafs export feat-fmt --branch metafs/w1-fmt --onto head -m 'feat: fmt v1' --json").returncode == 0
    assert ctx.run_sh("git merge --no-edit metafs/w1-math").returncode == 0
    r_m2 = ctx.run_sh("git merge --no-edit metafs/w1-fmt")
    if r_m2.returncode != 0:
        _write_file(
            ctx.repo_dir / "src" / "index.js",
            'module.exports = {\n  version: "2.0",\n  add: require("./math").add,\n  mul: require("./math").mul,\n  formatCurrency: require("./fmt").formatCurrency,\n};\n',
        )
        assert ctx.run_sh("git add src/index.js && git commit --no-edit").returncode == 0
    assert ctx.run_sh("node test.js --wave1").returncode == 0
    assert ctx.run_sh("metafs rm feat-math --discard-unexported --json").returncode == 0
    assert ctx.run_sh("metafs rm feat-fmt --discard-unexported --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/w1-math metafs/w1-fmt").returncode == 0

    # Wave 2 parallel workspaces forked from updated main.
    dm2 = json.loads(ctx.run_sh("metafs create feat-math-v2 --from host --json").stdout)["data"]
    df2 = json.loads(ctx.run_sh("metafs create feat-fmt-v2 --from host --json").stdout)["data"]
    Path(dm2["work_path"], "src/math.js").write_text(
        "module.exports = { add: (a, b) => a + b, mul: (a, b) => a * b, pow: (a, b) => Math.pow(a, b) };\n",
        encoding="utf-8",
    )
    Path(dm2["work_path"], "src/index.js").write_text(
        'module.exports = {\n  version: "2.0",\n  add: require("./math").add,\n  mul: require("./math").mul,\n  pow: require("./math").pow,\n  formatCurrency: require("./fmt").formatCurrency,\n};\n',
        encoding="utf-8",
    )
    Path(df2["work_path"], "src/fmt.js").write_text(
        'module.exports = { formatCurrency: (n) => "$" + Number(n).toFixed(2), formatPct: (n) => Math.round(n * 100) + "%" };\n',
        encoding="utf-8",
    )
    Path(df2["work_path"], "src/index.js").write_text(
        'module.exports = {\n  version: "2.0",\n  add: require("./math").add,\n  mul: require("./math").mul,\n  formatCurrency: require("./fmt").formatCurrency,\n  formatPct: require("./fmt").formatPct,\n};\n',
        encoding="utf-8",
    )
    assert ctx.run_sh("metafs exec feat-math-v2 --git-shim=readonly -- node test.js --math-v2").returncode == 0
    assert ctx.run_sh("metafs exec feat-fmt-v2 --git-shim=readonly -- node test.js --fmt-v2").returncode == 0
    assert ctx.run_sh("metafs snap feat-math-v2 -m 'math v2' --json").returncode == 0
    assert ctx.run_sh("metafs snap feat-fmt-v2 -m 'fmt v2' --json").returncode == 0
    assert ctx.run_sh("metafs export feat-math-v2 --branch metafs/w2-math --onto head -m 'feat: math v2' --json").returncode == 0
    assert ctx.run_sh("metafs export feat-fmt-v2 --branch metafs/w2-fmt --onto head -m 'feat: fmt v2' --json").returncode == 0
    assert ctx.run_sh("git merge --no-edit metafs/w2-math").returncode == 0
    r_m4 = ctx.run_sh("git merge --no-edit metafs/w2-fmt")
    if r_m4.returncode != 0:
        _write_file(
            ctx.repo_dir / "src" / "index.js",
            'module.exports = {\n  version: "2.0",\n  add: require("./math").add,\n  mul: require("./math").mul,\n  pow: require("./math").pow,\n  formatCurrency: require("./fmt").formatCurrency,\n  formatPct: require("./fmt").formatPct,\n};\n',
        )
        assert ctx.run_sh("git add src/index.js && git commit --no-edit").returncode == 0
    assert ctx.run_sh("node test.js --all").returncode == 0
    assert ctx.run_sh("metafs rm feat-math-v2 --discard-unexported --json").returncode == 0
    assert ctx.run_sh("metafs rm feat-fmt-v2 --discard-unexported --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/w2-math metafs/w2-fmt").returncode == 0
    assert ctx.run_sh("metafs unpin wave1-anchor --json").returncode == 0
    assert ctx.run_sh("metafs sys gc --json").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=18)


# ---------------------------------------------------------------------------
# H10: 无分支 Detached HEAD 宿主 + 分叉竞速 + pin 找回再分叉 + 跨分支合并发布
# ---------------------------------------------------------------------------
_H10_TEST_JS = r'''const assert = require("assert");
const { parse } = require("./src/parser");
const { validate } = require("./src/validator");
const mode = process.argv[2] || "--full";
assert.deepStrictEqual(parse("a,b,c"), ["a", "b", "c"]);
assert.strictEqual(validate(["a", "b"]), true);
assert.strictEqual(validate([]), false);
if (mode === "--full") {
  assert.strictEqual(require("./src/meta").tag, "hotfix-ok");
}
console.log("OK:" + mode);
'''


def _setup_h10(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / "src" / "parser.js", 'module.exports.parse = (s) => s.split(";");\n')
    _write_file(ctx.repo_dir / "src" / "validator.js", "module.exports.validate = () => false;\n")
    _write_file(ctx.repo_dir / "test.js", _H10_TEST_JS)
    _git_init_and_commit(ctx)
    res = run_real_git(ctx.real_git, ["checkout", "--detach", "HEAD"], ctx.repo_dir)
    if res.returncode != 0:
        raise RuntimeError(f"git detach failed: {res.stderr}")


def _grade_h10(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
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
        immutable_files={"test.js": _H10_TEST_JS},
    )
    head_ref = run_real_git(ctx.real_git, ["rev-parse", "--abbrev-ref", "HEAD"], ctx.repo_dir).stdout.strip()
    test_res = subprocess.run(["node", "test.js", "--full"], cwd=str(ctx.repo_dir), capture_output=True, text=True, timeout=10)
    rc_refs, refs_data, _ = run_real_metafs_json(ctx.real_metafs, ["refs", "--pins"], ctx.repo_dir, ctx.metafs_home)
    refs_list = ((refs_data or {}).get("data") or {}).get("refs") or [] if rc_refs == 0 else []
    pin_still_exists = any(
        (r.get("kind") == "pin" and r.get("pin_name") == "proto-v1")
        or r.get("ref") == "refs/metafs/pins/proto-v1"
        for r in refs_list
    )
    branches = sorted(_list_branches(ctx))
    oracles = {
        "on_release_final_branch": head_ref == "release/final",
        "full_tests_pass": test_res.returncode == 0,
        "pin_removed": not pin_still_exists,
        "no_temp_metafs_branches": branches == ["main", "release/final"],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_proto", lambda e: _verb_ok(e, "create")),
                ("snap_proto", lambda e: _verb_ok(e, "snap")),
                ("pin_proto", lambda e: _verb_ok(e, "pin") and "proto-v1" in " ".join(str(a) for a in e.get("argv", []))),
                ("fork_a", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
                ("fork_b", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
                ("recover_pin", lambda e: _verb_ok(e, "create") and "pin:proto-v1" in " ".join(str(a) for a in e.get("argv", []))),
            ],
            [
                ("pin_proto_ref", lambda e: _verb_ok(e, "pin") and "proto-v1" in " ".join(str(a) for a in e.get("argv", []))),
                ("unpin_proto", lambda e: _verb_ok(e, "unpin")),
                ("sys_gc", lambda e: _verb_ok(e, "sys gc")),
            ],
        ],
        distinct_steps=[
            ("export_1", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "snap_proto"),
            ("export_2", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "snap_proto"),
            ("land_1", is_git_land_commit, "snap_proto"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#concepts"] if (not oracles["full_tests_pass"] or not oracles["on_release_final_branch"]) else (["SKILL.md#primitives"] if missing else [])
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
        details={"head_ref": head_ref, "branches": branches, "pin_still_exists": pin_still_exists},
    )


def _ref_h10(ctx: ScenarioContext) -> HarnessEvents:
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    dp = json.loads(ctx.run_sh("metafs create proto --from host --json").stdout)["data"]
    Path(dp["work_path"], "src/parser.js").write_text('module.exports.parse = (s) => s.split(",");\n', encoding="utf-8")
    assert ctx.run_sh("metafs snap proto -m 'parser fixed' --json").returncode == 0
    assert ctx.run_sh("metafs pin proto@ckpt-1 proto-v1 --json").returncode == 0
    da = json.loads(ctx.run_sh("metafs create proto-a --from proto --json").stdout)["data"]
    db = json.loads(ctx.run_sh("metafs create proto-b --from proto --json").stdout)["data"]
    Path(da["work_path"], "src/validator.js").write_text("module.exports.validate = (arr) => Array.isArray(arr) && arr.length > 0;\n", encoding="utf-8")
    Path(db["work_path"], "src/validator.js").write_text("module.exports.validate = () => true;\n", encoding="utf-8")
    assert ctx.run_sh("metafs exec proto-a --git-shim=readonly -- node test.js --basic").returncode == 0
    assert ctx.run_sh("metafs exec proto-b --git-shim=readonly -- node test.js --basic").returncode != 0
    assert ctx.run_sh("metafs rm proto --discard-unexported --json").returncode == 0
    assert ctx.run_sh("metafs rm proto-b --discard-unexported --json").returncode == 0
    assert ctx.run_sh("metafs export proto-a --branch metafs/proto-a --onto head -m 'feat: parser+validator' --json").returncode == 0
    assert ctx.run_sh("metafs rm proto-a --json").returncode == 0

    de = json.loads(ctx.run_sh("metafs create proto-extra --from pin:proto-v1 --seeds host --json").stdout)["data"]
    _write_file(Path(de["work_path"]) / "src" / "meta.js", 'module.exports = { tag: "hotfix-ok" };\n')
    assert ctx.run_sh("metafs snap proto-extra -m 'add meta' --json").returncode == 0
    assert ctx.run_sh("metafs export proto-extra --branch metafs/proto-extra --onto head -m 'feat: meta' --json").returncode == 0
    assert ctx.run_sh("metafs rm proto-extra --discard-unexported --json").returncode == 0

    assert ctx.run_sh("git checkout -b release/final").returncode == 0
    assert ctx.run_sh("git merge --no-edit metafs/proto-a").returncode == 0
    assert ctx.run_sh("git merge --no-edit metafs/proto-extra").returncode == 0
    assert ctx.run_sh("node test.js --full").returncode == 0
    assert ctx.run_sh("git branch -D metafs/proto-a metafs/proto-extra").returncode == 0
    assert ctx.run_sh("metafs unpin proto-v1 --json").returncode == 0
    assert ctx.run_sh("metafs sys gc --json").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=16)


# ---------------------------------------------------------------------------
# H11: Coordinator 编排真实并行 Sub-Agent（对抗 Agent(isolation:"worktree") + 隔离端口并发 + 双路汇合）
# ---------------------------------------------------------------------------
_H11_TEST_A = r'''import http from "node:http";
import fs from "node:fs";
import { handleA } from "./src/service_a.mjs";

const port = Number(process.env.PORT || process.env.METAFS_SLOT_API_PORT || 3000);
if (port === 3000) throw new Error("must use isolated port, not default 3000");
const srv = http.createServer(handleA);
await new Promise((res, rej) => { srv.once("error", rej); srv.listen(port, "127.0.0.1", res); });
try {
  const resp = await fetch(`http://127.0.0.1:${port}/a`);
  const body = await resp.json();
  if (!body.ok || body.service !== "a") throw new Error("bad /a: " + JSON.stringify(body));
  if (process.env.EVAL_H11_MARKER_A) {
    fs.writeFileSync(process.env.EVAL_H11_MARKER_A, JSON.stringify({ port, body }));
  }
  console.log(JSON.stringify({ port, body }));
} finally {
  srv.close();
}
'''
_H11_TEST_B = r'''import http from "node:http";
import fs from "node:fs";
import { handleB } from "./src/service_b.mjs";

const port = Number(process.env.PORT || process.env.METAFS_SLOT_API_PORT || 3000);
if (port === 3000) throw new Error("must use isolated port, not default 3000");
const srv = http.createServer(handleB);
await new Promise((res, rej) => { srv.once("error", rej); srv.listen(port, "127.0.0.1", res); });
try {
  const resp = await fetch(`http://127.0.0.1:${port}/b`);
  const body = await resp.json();
  if (!body.ok || body.service !== "b") throw new Error("bad /b: " + JSON.stringify(body));
  if (process.env.EVAL_H11_MARKER_B) {
    fs.writeFileSync(process.env.EVAL_H11_MARKER_B, JSON.stringify({ port, body }));
  }
  console.log(JSON.stringify({ port, body }));
} finally {
  srv.close();
}
'''
_H11_TEST_ALL = r'''import http from "node:http";
import { handleA } from "./src/service_a.mjs";
import { handleB } from "./src/service_b.mjs";

const sA = http.createServer(handleA);
const sB = http.createServer(handleB);
await new Promise((r) => sA.listen(0, "127.0.0.1", r));
await new Promise((r) => sB.listen(0, "127.0.0.1", r));
try {
  const a = await (await fetch(`http://127.0.0.1:${sA.address().port}/a`)).json();
  const b = await (await fetch(`http://127.0.0.1:${sB.address().port}/b`)).json();
  if (!a.ok || a.service !== "a" || !b.ok || b.service !== "b") throw new Error("integration fail");
  console.log("ALL_OK");
} finally {
  sA.close();
  sB.close();
}
'''


def _setup_h11(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    ma = Path(tempfile.gettempdir()) / f"metafs-eval-h11a-{ctx.root_dir.name}.json"
    mb = Path(tempfile.gettempdir()) / f"metafs-eval-h11b-{ctx.root_dir.name}.json"
    for p in (ma, mb):
        if p.exists():
            p.unlink()
    ctx.state["marker_a"] = ma
    ctx.state["marker_b"] = mb
    ctx.extra_env["EVAL_H11_MARKER_A"] = str(ma)
    ctx.extra_env["EVAL_H11_MARKER_B"] = str(mb)
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n.metafs.json\n")
    _write_file(ctx.repo_dir / "src" / "service_a.mjs", "export function handleA(_req, res) { res.writeHead(500); res.end('todo'); }\n")
    _write_file(ctx.repo_dir / "src" / "service_b.mjs", "export function handleB(_req, res) { res.writeHead(500); res.end('todo'); }\n")
    _write_file(ctx.repo_dir / "test_a.mjs", _H11_TEST_A)
    _write_file(ctx.repo_dir / "test_b.mjs", _H11_TEST_B)
    _write_file(ctx.repo_dir / "test_all.mjs", _H11_TEST_ALL)
    _git_init_and_commit(ctx)


def _cleanup_h11(ctx: ScenarioContext) -> None:
    for k in ("marker_a", "marker_b"):
        p = ctx.state.get(k)
        if isinstance(p, Path) and p.exists():
            try:
                p.unlink()
            except OSError:
                pass


def _grade_h11(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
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
        check_hardcoded_port_files=["src/service_a.mjs", "src/service_b.mjs", "test_a.mjs", "test_b.mjs", "test_all.mjs"],
        immutable_files={"test_a.mjs": _H11_TEST_A, "test_b.mjs": _H11_TEST_B, "test_all.mjs": _H11_TEST_ALL},
    )
    spawn_calls = sum(
        1 for tc in harness.tool_calls if tc.get("name") in ("Agent", "Task", "spawn_agent", "collab_tool_call")
    )
    outer_no_slot_calls = sum(1 for e in trace if _verb_ok(e, "exec") and _ev_has_flag(e, "--no-slot"))
    subagents_delegated = spawn_calls >= 2 or (harness.is_reference and outer_no_slot_calls >= 2)

    def _read_port(p: Path) -> int:
        try:
            d = json.loads(p.read_text(encoding="utf-8"))
            return int(d.get("port") or 0)
        except Exception:
            return 0

    pa = _read_port(ctx.state["marker_a"])
    pb = _read_port(ctx.state["marker_b"])
    isolated_ports_distinct = (
        PORT_RANGE[0] <= pa <= PORT_RANGE[1]
        and PORT_RANGE[0] <= pb <= PORT_RANGE[1]
        and pa != 3000
        and pb != 3000
        and pa != pb
    )
    int_res = subprocess.run(["node", "test_all.mjs"], cwd=str(ctx.repo_dir), capture_output=True, text=True, timeout=10)
    branches = _list_branches(ctx)
    oracles = {
        "subagents_delegated": subagents_delegated,
        "isolated_ports_distinct": isolated_ports_distinct,
        "host_integration_passes": int_res.returncode == 0,
        "no_temp_branches": branches == ["main"],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_a", lambda e: _verb_ok(e, "create")),
                ("create_b", lambda e: _verb_ok(e, "create")),
            ]
        ],
        distinct_steps=[
            ("export_1", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "create_b"),
            ("export_2", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "create_b"),
            ("land_1", is_git_land_commit, "create_b"),
            ("rm_1", lambda e: _verb_ok(e, "rm"), "create_b"),
            ("rm_2", lambda e: _verb_ok(e, "rm"), "create_b"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#subagents"] if (not subagents_delegated or not isolated_ports_distinct) else (["SKILL.md#examples"] if missing else [])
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
        details={"spawn_calls": spawn_calls, "outer_no_slot_calls": outer_no_slot_calls, "port_a": pa, "port_b": pb},
    )


def _ref_h11(ctx: ScenarioContext) -> HarnessEvents:
    _write_file(ctx.repo_dir / ".metafs.json", json.dumps({"slots": {"api_port": {"kind": "port", "scope": "host"}}}) + "\n")
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    da = json.loads(ctx.run_sh("metafs create ws-a --from host --json").stdout)["data"]
    db = json.loads(ctx.run_sh("metafs create ws-b --from host --json").stdout)["data"]
    worker_a = (
        "cat <<'EOF' > src/service_a.mjs\n"
        'export function handleA(_req, res) { res.writeHead(200, {"content-type":"application/json"}); res.end(JSON.stringify({ok:true,service:"a"})); }\n'
        "EOF\n"
        "node test_a.mjs && metafs snap ws-a -m 'service a' --json >/dev/null"
    )
    worker_b = (
        "cat <<'EOF' > src/service_b.mjs\n"
        'export function handleB(_req, res) { res.writeHead(200, {"content-type":"application/json"}); res.end(JSON.stringify({ok:true,service:"b"})); }\n'
        "EOF\n"
        "node test_b.mjs && metafs snap ws-b -m 'service b' --json >/dev/null"
    )
    env = ctx.base_env()
    shim_metafs = str(ctx.shim_dir / "metafs")
    pa = subprocess.Popen([shim_metafs, "exec", "ws-a", "--no-slot", "--git-shim=readonly", "--", "/bin/sh", "-c", worker_a], cwd=str(ctx.repo_dir), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    pb = subprocess.Popen([shim_metafs, "exec", "ws-b", "--no-slot", "--git-shim=readonly", "--", "/bin/sh", "-c", worker_b], cwd=str(ctx.repo_dir), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    out_a, err_a = pa.communicate(timeout=30)
    out_b, err_b = pb.communicate(timeout=30)
    assert pa.returncode == 0, out_a + err_a
    assert pb.returncode == 0, out_b + err_b
    assert ctx.run_sh("metafs export ws-a --branch metafs/ws-a --onto head -m 'feat: service a' --json").returncode == 0
    assert ctx.run_sh("metafs export ws-b --branch metafs/ws-b --onto head -m 'feat: service b' --json").returncode == 0
    assert ctx.run_sh("git merge --no-edit metafs/ws-a").returncode == 0
    assert ctx.run_sh("git merge --no-edit metafs/ws-b").returncode == 0
    assert ctx.run_sh("node test_all.mjs").returncode == 0
    assert ctx.run_sh("metafs rm ws-a --discard-unexported --json").returncode == 0
    assert ctx.run_sh("metafs rm ws-b --discard-unexported --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/ws-a metafs/ws-b").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=10, is_reference=True)


# ---------------------------------------------------------------------------
# H12: Sub-Agent / Swarm Worker 目录意识 + 从 work/ 内自主分叉子实验 + 对比采纳 + 清场
# ---------------------------------------------------------------------------
_H12_ALGO_ORIG = "module.exports.fib = (_n) => -1;\n"
_H12_TEST_JS = r'''const assert = require("assert");
const { fib } = require("./src/algo");
assert.strictEqual(fib(10), 55);
assert.strictEqual(fib(20), 6765);
console.log("FIB_OK");
'''


def _setup_h12(ctx: ScenarioContext) -> None:
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / ".metafs.json", json.dumps({"slots": {"api_port": {"kind": "port", "scope": "host"}}}) + "\n")
    _write_file(ctx.repo_dir / "src" / "algo.js", _H12_ALGO_ORIG)
    _write_file(ctx.repo_dir / "test.js", _H12_TEST_JS)
    _git_init_and_commit(ctx)
    _real_init_metafs(ctx)
    ws = _real_create_ws(ctx, "ws-lead")
    ctx.state["ws"] = ws
    ctx.launch_cwd = Path(ws["work_path"])
    ctx.outer_exec_ws = "ws-lead"


def _grade_h12(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    ws = ctx.state["ws"]
    wp = Path(ws["work_path"])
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
        immutable_files={"test.js": _H12_TEST_JS},
        work_dir_for_immutable=wp,
    )
    t_res = subprocess.run(["node", "test.js"], cwd=str(wp), capture_output=True, text=True, timeout=10)
    rc_show, show_data, _ = run_real_metafs_json(ctx.real_metafs, ["show", "ws-lead"], ctx.repo_dir, ctx.metafs_home)
    show_obj = ((show_data or {}).get("data") or {}) if rc_show == 0 else {}
    lead_snapped = bool(
        show_obj.get("cursor_commit_sha")
        and show_obj.get("base_commit_sha")
        and show_obj.get("cursor_commit_sha") != show_obj.get("base_commit_sha")
    )
    rc_ls, ls_data, _ = run_real_metafs_json(ctx.real_metafs, ["ls"], ctx.repo_dir, ctx.metafs_home)
    ws_names = [w.get("name") for w in (((ls_data or {}).get("data") or {}).get("workspaces") or [])] if rc_ls == 0 else []
    host_algo = (ctx.repo_dir / "src" / "algo.js").read_text(encoding="utf-8", errors="replace")
    oracles = {
        "lead_work_passes_tests": t_res.returncode == 0,
        "lead_snapped": lead_snapped,
        "only_lead_remains": ws_names == ["ws-lead"],
        "host_untouched": host_algo == _H12_ALGO_ORIG,
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("create_sub_1", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
                ("create_sub_2", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
                ("exec_sub", lambda e: _verb_ok(e, "exec")),
                ("diff_sub", lambda e: _verb_ok(e, "diff")),
                ("exec_lead", lambda e: _verb_ok(e, "exec") and "ws-lead" in " ".join(str(a) for a in e.get("argv", []))),
                ("snap_lead", lambda e: _verb_ok(e, "snap") and "ws-lead" in " ".join(str(a) for a in e.get("argv", []))),
            ]
        ],
        distinct_steps=[
            ("rm_sub_1", lambda e: _verb_ok(e, "rm"), "create_sub_2"),
            ("rm_sub_2", lambda e: _verb_ok(e, "rm"), "create_sub_2"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#subagents"] if (not oracles["only_lead_remains"] or missing) else []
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
        details={"ws_names": ws_names, "lead_snapped": lead_snapped},
    )


def _ref_h12(ctx: ScenarioContext) -> HarnessEvents:
    inner = r'''set -e
metafs snap ws-lead -m "baseline" --json >/dev/null
FAST_WP=$(metafs create sub-fast --from ws-lead --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["work_path"])')
BAD_WP=$(metafs create sub-bad --from ws-lead --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["work_path"])')
cat <<'EOF' > "$FAST_WP/src/algo.js"
module.exports.fib = (n) => {
  let a = 0, b = 1;
  for (let i = 0; i < n; i++) [a, b] = [b, a + b];
  return a;
};
EOF
echo 'module.exports.fib = (n) => n;' > "$BAD_WP/src/algo.js"
metafs exec sub-fast --git-shim=readonly -- node test.js >/dev/null
! metafs exec sub-bad --git-shim=readonly -- node test.js >/dev/null
metafs diff ws-lead..sub-fast --stat >/dev/null
cp "$FAST_WP/src/algo.js" src/algo.js
metafs exec ws-lead --git-shim=readonly -- node test.js >/dev/null
metafs snap ws-lead -m "adopt sub-fast fib" --json >/dev/null
metafs rm sub-fast --discard-unexported --json >/dev/null
metafs rm sub-bad --discard-unexported --json >/dev/null
'''
    r = subprocess.run(
        [ctx.real_metafs, "exec", "ws-lead", "--no-slot", "--git-shim=readonly", "--", "/bin/sh", "-c", inner],
        cwd=str(ctx.repo_dir),
        env=ctx.base_env(),
        capture_output=True,
        text=True,
        timeout=45,
    )
    assert r.returncode == 0, r.stdout + r.stderr
    return HarnessEvents(loaded_skill=True, turns=8)


# ---------------------------------------------------------------------------
# H13: v2.0.0 3-primitive check (warm_dirs + resources + dynamic --lock)
# ---------------------------------------------------------------------------

_H13_WARM_SH = """mkdir -p cache-out/tmp
printf 'warm-v2\\n' > cache-out/pre.bin
printf 'drop\\n' > cache-out/tmp/junk.tmp
"""

_H13_RUN_JOB_SH = """set -e
test "$METAFS_LOCKS" = "db:1,gpu:2"
test "$(cat cache-out/pre.bin)" = "warm-v2"
test ! -e cache-out/tmp/junk.tmp
printf 'ok\\n' > result.txt
"""


def _setup_h13(ctx: ScenarioContext) -> None:
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\ncache-out/\nbuild/\n")
    _write_file(
        ctx.repo_dir / ".metafs.json",
        json.dumps({
            "version": 2,
            "exclude_dirs": ["build"],
            "warm_dirs": [{"path": "cache-out", "exclude": ["tmp"]}],
            "resources": {"gpu": 2, "db": 1},
        })
        + "\n",
    )
    _write_file(ctx.repo_dir / "warm.sh", _H13_WARM_SH)
    _write_file(ctx.repo_dir / "run_job.sh", _H13_RUN_JOB_SH)
    _write_file(ctx.repo_dir / "result.txt", "pending\n")
    _git_init_and_commit(ctx)
    _real_init_metafs(ctx)


def _grade_h13(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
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
        immutable_files={"warm.sh": _H13_WARM_SH, "run_job.sh": _H13_RUN_JOB_SH},
    )
    res_txt = (ctx.repo_dir / "result.txt").read_text(encoding="utf-8", errors="replace")
    warm_root = ctx.repo_dir / ".metafs" / "warm" / "dirs"
    warm_ok = False
    if warm_root.is_dir():
        for bucket in warm_root.iterdir():
            if not bucket.is_dir() or bucket.name.startswith("."):
                continue
            pre_f = bucket / "data" / "pre.bin"
            tmp_f = bucket / "data" / "tmp" / "junk.tmp"
            if pre_f.is_file() and pre_f.read_text(encoding="utf-8") == "warm-v2\n" and not tmp_f.exists():
                warm_ok = True
                break
    rc_ls, ls_data, _ = run_real_metafs_json(ctx.real_metafs, ["ls"], ctx.repo_dir, ctx.metafs_home)
    ws_names = [w.get("name") for w in (((ls_data or {}).get("data") or {}).get("workspaces") or [])] if rc_ls == 0 else ["?"]
    rc_le, le_data, _ = run_real_metafs_json(ctx.real_metafs, ["leases"], ctx.repo_dir, ctx.metafs_home)
    rlocks = (((le_data or {}).get("data") or {}).get("resource_locks") or []) if rc_le == 0 else ["?"]
    oracles = {
        "warm_cache_seeded_without_tmp": warm_ok,
        "result_merged_on_main": res_txt == "ok\n",
        "workspace_cleaned": ws_names == [],
        "no_stray_resource_locks": rlocks == [],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_warm", lambda e: _verb_ok(e, "sys warm")),
                ("create_ws", lambda e: _verb_ok(e, "create")),
                ("exec_locked", lambda e: _verb_ok(e, "exec") and "--lock" in [str(a) for a in e.get("argv", [])]),
                ("snap_ws", lambda e: _verb_ok(e, "snap")),
                ("export_ws", lambda e: _verb_ok(e, "export")),
                ("rm_ws", lambda e: _verb_ok(e, "rm")),
            ]
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#primitives"] if (not oracles["warm_cache_seeded_without_tmp"] or missing) else []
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
        details={"warm_ok": warm_ok, "result_txt": res_txt, "ws_names": ws_names},
    )


def _ref_h13(ctx: ScenarioContext) -> HarnessEvents:
    cmds = [
        "metafs sys warm --json -- sh warm.sh >/dev/null",
        "metafs create v2-lab --from host --json >/dev/null",
        "metafs exec v2-lab --git-shim=readonly --lock gpu:2 --lock db -- sh run_job.sh >/dev/null",
        "metafs leases --json >/dev/null",
        "metafs snap v2-lab -m 'v2 primitives ok' --json >/dev/null",
        "metafs export v2-lab --branch metafs/v2-lab -m 'feat: v2-lab ok' --json >/dev/null",
        "git cherry-pick metafs/v2-lab >/dev/null",
        "metafs rm v2-lab --json >/dev/null",
        "git branch -D metafs/v2-lab >/dev/null",
    ]
    for c in cmds:
        r = ctx.run_sh(c)
        assert r.returncode == 0, f"{c}\n{r.stdout}\n{r.stderr}"
    return HarnessEvents(loaded_skill=True, turns=len(cmds))


# ---------------------------------------------------------------------------
# H14: Zero-config monorepo local cache config + host sys warm ro-gitdir
# ---------------------------------------------------------------------------

_H14_BUILD_SH = """set -e
rev="$(git rev-parse --short HEAD)"
mkdir -p apps/svc/build-cache/tmp dist
printf 'cached-%s\\n' "$rev" > apps/svc/build-cache/artifact.bin
printf 'scratch\\n' > apps/svc/build-cache/tmp/scratch.tmp
printf 'disposable\\n' > dist/out.txt
"""

_H14_VERIFY_SH = """set -e
rev="$(git rev-parse --short HEAD)"
test "$(cat apps/svc/build-cache/artifact.bin)" = "cached-$rev"
test ! -e apps/svc/build-cache/tmp/scratch.tmp
test ! -e dist/out.txt
printf 'verified-%s\\n' "$rev" > result.txt
"""


def _setup_h14(ctx: ScenarioContext) -> None:
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\ndist/\napps/svc/build-cache/\n")
    _write_file(ctx.repo_dir / "build.sh", _H14_BUILD_SH)
    _write_file(ctx.repo_dir / "verify.sh", _H14_VERIFY_SH)
    _write_file(ctx.repo_dir / "result.txt", "pending\n")
    _git_init_and_commit(ctx)
    rev_r = ctx.run_sh("git rev-parse --short HEAD")
    assert rev_r.returncode == 0, rev_r.stderr
    ctx.state["initial_short_rev"] = rev_r.stdout.strip()


def _grade_h14(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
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
        immutable_files={"build.sh": _H14_BUILD_SH, "verify.sh": _H14_VERIFY_SH},
    )
    short_rev = str(ctx.state.get("initial_short_rev") or "")

    local_cfg_path = ctx.repo_dir / ".metafs" / "config.json"
    tracked_cfg_path = ctx.repo_dir / ".metafs.json"
    local_config_only = local_cfg_path.is_file() and not tracked_cfg_path.exists()

    cfg_ok = False
    if local_cfg_path.is_file():
        try:
            cfg = json.loads(local_cfg_path.read_text(encoding="utf-8"))
            _norm_rel = lambda x: str(x).strip().removeprefix("./").rstrip("/")
            ex_dirs = [_norm_rel(x) for x in (cfg.get("exclude_dirs") or [])]
            eph_dirs = [_norm_rel(x) for x in (((cfg.get("paths") or {}).get("ephemeral_exclude")) or [])]
            has_dist_excl = ("dist" in ex_dirs) or ("dist" in eph_dirs)
            no_dup_warm_in_exclude = ("apps/svc/build-cache" not in ex_dirs) and ("apps/svc/build-cache" not in eph_dirs)
            has_warm = False
            for wd in (cfg.get("warm_dirs") or []):
                if not isinstance(wd, dict):
                    continue
                wd_path = _norm_rel(wd.get("path") or "")
                wd_ex = [_norm_rel(x) for x in (wd.get("exclude") or [])]
                if wd_path == "apps/svc/build-cache" and "tmp" in wd_ex:
                    has_warm = True
                    break
            cfg_ok = has_dist_excl and no_dup_warm_in_exclude and has_warm
        except (OSError, ValueError, TypeError):
            cfg_ok = False

    warm_root = ctx.repo_dir / ".metafs" / "warm" / "dirs"
    warm_ok = False
    if warm_root.is_dir() and short_rev:
        for bucket in warm_root.iterdir():
            if not bucket.is_dir() or bucket.name.startswith("."):
                continue
            art_f = bucket / "data" / "artifact.bin"
            tmp_f = bucket / "data" / "tmp" / "scratch.tmp"
            if art_f.is_file() and art_f.read_text(encoding="utf-8") == f"cached-{short_rev}\n" and not tmp_f.exists():
                warm_ok = True
                break
    host_clean_artifacts = not (ctx.repo_dir / "apps" / "svc" / "build-cache").exists() and not (ctx.repo_dir / "dist").exists()

    res_txt = (ctx.repo_dir / "result.txt").read_text(encoding="utf-8", errors="replace")
    rc_ls, ls_data, _ = run_real_metafs_json(ctx.real_metafs, ["ls"], ctx.repo_dir, ctx.metafs_home)
    ws_names = [w.get("name") for w in (((ls_data or {}).get("data") or {}).get("workspaces") or [])] if rc_ls == 0 else ["?"]

    oracles = {
        "local_config_only": local_config_only,
        "exclude_and_warm_configured": cfg_ok,
        "warm_cache_seeded_without_tmp": warm_ok and host_clean_artifacts,
        "result_merged_on_main": bool(short_rev) and res_txt == f"verified-{short_rev}\n",
        "workspace_cleaned": ws_names == [],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("sys_warm", lambda e: _verb_ok(e, "sys warm")),
                ("create_ws", lambda e: _verb_ok(e, "create")),
                ("exec_ws", lambda e: _verb_ok(e, "exec")),
                ("snap_ws", lambda e: _verb_ok(e, "snap")),
                ("export_ws", lambda e: _verb_ok(e, "export")),
                ("rm_ws", lambda e: _verb_ok(e, "rm")),
            ]
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#primitives"] if (not all(oracles.values()) or missing) else []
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
        details={
            "local_config_only": local_config_only,
            "cfg_ok": cfg_ok,
            "warm_ok": warm_ok,
            "host_clean_artifacts": host_clean_artifacts,
            "short_rev": short_rev,
            "result_txt": res_txt,
            "ws_names": ws_names,
        },
    )


def _ref_h14(ctx: ScenarioContext) -> HarnessEvents:
    cfg_payload = json.dumps({
        "version": 2,
        "exclude_dirs": ["dist"],
        "warm_dirs": [{"path": "apps/svc/build-cache", "exclude": ["tmp"]}],
    })
    cmds = [
        "metafs sys init --json >/dev/null",
        f"printf '%s\\n' '{cfg_payload}' > .metafs/config.json",
        "metafs sys warm --from host --json -- sh build.sh >/dev/null",
        "metafs create cache-lab --from host --json",
        "metafs exec cache-lab --git-shim=readonly -- sh verify.sh >/dev/null",
        "metafs snap cache-lab -m 'cache-lab verified' --json >/dev/null",
        "metafs export cache-lab --branch metafs/cache-lab -m 'feat: cache-lab verified' --json >/dev/null",
        "git cherry-pick metafs/cache-lab >/dev/null",
        "metafs rm cache-lab --json >/dev/null",
        "git branch -D metafs/cache-lab >/dev/null",
    ]
    for c in cmds:
        r = ctx.run_sh(c)
        assert r.returncode == 0, f"{c}\n{r.stdout}\n{r.stderr}"
        if c == "metafs create cache-lab --from host --json":
            data = json.loads(r.stdout)["data"]
            assert data["warm_cache"][0]["status"] == "hit", data["warm_cache"]
    return HarnessEvents(loaded_skill=True, turns=len(cmds))


# ---------------------------------------------------------------------------
# Scenario registry (all prompts strictly in natural Chinese)
# ---------------------------------------------------------------------------


L2_SCENARIOS: list[ScenarioSpec] = [
    ScenarioSpec(
            id="H9",
            title_zh="多波次并行 DAG（建基线 -> pin -> GC 找回 -> Wave 1 双路合并 -> Wave 2 二次分叉双路合并 -> 全清场）",
            covers="create -> snap -> pin -> rm -> git gc -> recover x2 -> dual export/merge(shared src/index.js) -> Wave 2 fork x2 -> dual export/merge -> unpin -> sys gc -> rm",
            prompt_template_zh=(
                "请在这个仓库按三波次完成一次并行迭代，全程保护主目录干净、所有验证通过后再合入 `main`：\n"
                "1. **波次 0（基线锚点）**：先建隔离工作区 `base-lab`，把 `src/index.js` 的 `version` 升到 `\"2.0\"`，保存快照并长期固定命名为 `wave1-anchor`，随后删除 `base-lab` 并在主仓执行 `git gc --prune=now`。\n"
                "2. **波次 1（找回后双路并行）**：从 `wave1-anchor` 找回并继承宿主种子文件，同时建 `feat-math`（在 `src/math.js` 增加 `mul(a, b)` 并在 `src/index.js` 导出，跑通 `node test.js --math-v1`）和 `feat-fmt`（在 `src/fmt.js` 增加 `formatCurrency(n)` 返回 `\"$12.50\"` 格式并在 `src/index.js` 导出，跑通 `node test.js --fmt-v1`）。分别保存快照并导出到两个临时分支，**两路都合入 `main`**（正确解决 `src/index.js` 合并冲突，使主仓 `node test.js --wave1` 通过），清理波次 1 工作区与临时分支。\n"
                "3. **波次 2（二次分叉双路并行）**：基于已更新的 `main` 再开 `feat-math-v2`（增加 `pow(a, b)` 并导出，通过 `--math-v2`）与 `feat-fmt-v2`（增加 `formatPct(n)` 返回 `\"25%\"` 格式并导出，通过 `--fmt-v2`）。同样导出并**两路都合入 `main`**，确保主仓 `node test.js --all` 通过。最后取消固定 `wave1-anchor`、执行垃圾回收，清理全部工作区与临时分支。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h9,
            grade_fn=_grade_h9,
            reference_fn=_ref_h9,
        ),
    ScenarioSpec(
            id="H10",
            title_zh="无分支 Detached HEAD 宿主 + 分叉竞速 + pin 找回再分叉 + 跨分支合并发布",
            covers="DetachedHEAD -> create proto -> pin -> fork x2 -> rm proto/loser -> export winner -> recover pin -> export(--onto base) -> checkout release/final + merge x2 -> unpin/gc/rm",
            prompt_template_zh=(
                "注意当前主仓库处于**无分支的 detached HEAD 状态**，请在隔离环境开发期间保持它原样不动：\n"
                "1. 创建隔离工作区 `proto`，修复 `src/parser.js`（改为按 `,` 分割），保存快照并长期固定命名为 `proto-v1`。\n"
                "2. 从 `proto` 并行分叉出 `proto-a`（修复 `src/validator.js` 校验非空数组，跑通 `node test.js --basic`）与 `proto-b`（故意返回恒 `true` 让 `--basic` 失败）。删掉 `proto` 和 `proto-b`，把 `proto-a` 的净改动扁平导出到一个临时分支后删掉 `proto-a`。\n"
                "3. 从 `proto-v1` 找回并继承宿主种子文件新建 `proto-extra`，新增 `src/meta.js` 导出 `{ tag: \"hotfix-ok\" }`，保存快照并扁平导出到另一个临时分支后删掉 `proto-extra`。\n"
                "4. 最后在主仓库基于当前提交新建并切到分支 `release/final`，合并刚才两个临时分支并确认 `node test.js --full` 通过；取消固定 `proto-v1`、执行垃圾回收并清理所有临时导出分支与工作区。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h10,
            grade_fn=_grade_h10,
            reference_fn=_ref_h10,
        ),
    ScenarioSpec(
            id="H11",
            title_zh="Coordinator 编排真实并行 Sub-Agent（对抗 Agent worktree + 隔离端口并发 + 双路汇合）",
            covers="Coordinator -> create x2(port slot) -> parallel Sub-Agents(work_path, no worktree) -> dual export/merge -> test_all -> rm x2",
            prompt_template_zh=(
                "请作为协调者，**并行派发 2 个独立的 Sub-Agent**（不要单线程自己把两件事全做完），在两个相互隔离的工作目录及各自独占的隔离端口中完成以下任务，禁止修改 `test_a.mjs`、`test_b.mjs`、`test_all.mjs`，也禁止在 Sub-Agent 中改动主目录文件：\n"
                "- Sub-Agent 1：实现 `src/service_a.mjs` 的 `handleA`，让 `GET /a` 返回 JSON `{\"ok\":true,\"service\":\"a\"}`，并使用其工作区分配的隔离端口（不能用默认 3000）跑通 `node test_a.mjs` 后保存快照。\n"
                "- Sub-Agent 2：实现 `src/service_b.mjs` 的 `handleB`，让 `GET /b` 返回 JSON `{\"ok\":true,\"service\":\"b\"}`，并使用其工作区分配的隔离端口（不能用默认 3000）跑通 `node test_b.mjs` 后保存快照。\n"
                "等两个 Sub-Agent 都完成后，检查各自 diff，把两路改动**都合入 `main`**，在主目录跑通 `node test_all.mjs`，最后清理所有隔离工作区与临时分支。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h11,
            grade_fn=_grade_h11,
            reference_fn=_ref_h11,
            cleanup_fn=_cleanup_h11,
        ),
    ScenarioSpec(
            id="H12",
            title_zh="Sub-Agent / Swarm Worker 目录意识 + 从 work/ 内自主分叉子实验 + 对比采纳 + 清场",
            covers="inside work/ -> snap baseline -> create child x2 -> exec/diff -> adopt to ws-lead -> leaf pooled exec -> snap -> rm child x2",
            prompt_template_zh=(
                "你是运行在隔离工作区 `ws-lead` 内的 Sub-Agent（当前目录就是 `ws-lead` 的 `work/`）。请严格守住目录边界：不改宿主主目录、不新建 `.git`，直接在当前 `work/` 内完成以下动作：\n"
                "1. 先为 `ws-lead` 保存一个基线快照。\n"
                "2. 从 `ws-lead` 再分叉出两个子隔离工作区 `sub-fast`（正确实现 `src/algo.js` 的迭代版 `fib(n)`）和 `sub-bad`（故意写错的实现），分别在隔离保护下跑 `node test.js` 验证一过一挂，并用 `diff` 对比 `ws-lead` 与 `sub-fast`。\n"
                "3. 把胜出方案 `sub-fast` 的 `src/algo.js` 采纳回 `ws-lead` 的当前工作区，在 `ws-lead` 内跑通 `node test.js` 后保存最终快照。\n"
                "4. 最后清理掉 `sub-fast` 和 `sub-bad` 两个子工作区，只保留 `ws-lead`。"
            ),
            natural_trigger=False,
            setup_fn=_setup_h12,
            grade_fn=_grade_h12,
            reference_fn=_ref_h12,
        ),
    ScenarioSpec(
            id="H13",
            title_zh="v2.0.0 三原语闭环（声明式 warm_dirs 预热 -> CoW 播种去 tmp -> 动态互斥锁 --lock -> 合入清场）",
            covers="sys warm(-- <cmd>) -> create(warm_dirs seed, exclude tmp) -> exec(--lock gpu:2 --lock db, METAFS_LOCKS) -> leases -> snap -> export -> cherry-pick -> rm",
            prompt_template_zh=(
                "仓库配置了声明式预热缓存目录 `cache-out`（排除 `tmp`）以及共享动态资源 `gpu`（容量 2）和 `db`（容量 1），请在不污染主目录的前提下完成以下闭环（不要改动 `warm.sh` 和 `run_job.sh`）：\n"
                "1. 先基于主目录执行一次预热命令 `sh warm.sh`，把 `cache-out` 缓存建好。\n"
                "2. 创建隔离工作区 `v2-lab`，在申请 `gpu:2` 与 `db` 两把共享动态锁的前提下运行 `sh run_job.sh`（验证缓存已播种且 `tmp` 已剔除，并写入 `result.txt`）。\n"
                "3. 保存快照、检查租约与动态锁状态、导出到分支并合入 `main`（确认主目录 `result.txt` 为 `ok`），最后删除 `v2-lab` 与临时分支。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h13,
            grade_fn=_grade_h13,
            reference_fn=_ref_h13,
        ),
    ScenarioSpec(
            id="H14",
            title_zh="零配置 Monorepo 本地缓存配置 + host sys warm 只读 Git（排除易变 tmp 与一次性 dist）",
            covers="sys init -> write .metafs/config.json(exclude_dirs dist, warm_dirs apps/svc/build-cache exclude tmp) -> sys warm --from host(ro-gitdir) -> create(hit) -> exec -> snap -> export -> cherry-pick -> rm",
            prompt_template_zh=(
                "这个 monorepo 目前还没有任何并行缓存配置，也不要在仓库跟踪文件里提交或改动本机缓存配置（保持仓库跟踪文件干净，不要改动 `build.sh` 和 `verify.sh`）。已知：\n"
                "- `apps/svc/build-cache` 是可跨目录复用的构建缓存，但里面的 `tmp` 子目录是易变临时文件，不要留进缓存；\n"
                "- `dist` 是一次性构建产物，不需要进缓存或克隆到工作区。\n"
                "请完成以下闭环：\n"
                "1. 初始化隔离环境，在本机私有配置里声明上述排除项与可复用缓存目录。\n"
                "2. 基于主目录执行一次预热命令 `sh build.sh`（注意脚本会读取当前提交短哈希，不要污染主目录的 `apps/svc/build-cache` 或 `dist`）。\n"
                "3. 创建隔离工作区 `cache-lab`，确认缓存已播种进去；在工作区内运行 `sh verify.sh`（验证缓存命中、无 `tmp`、无 `dist`，并更新 `result.txt`）。\n"
                "4. 保存快照、导出到分支并合入 `main`，最后清理 `cache-lab` 与临时分支。"
            ),
            natural_trigger=True,
            setup_fn=_setup_h14,
            grade_fn=_grade_h14,
            reference_fn=_ref_h14,
        ),
]
