"""Open-ended vague-goal evaluation scenarios (O1-O3).

Unlike recipe-style scenarios, O1-O3 intentionally omit workspace names,
command sequences, and MetaFS terminology to test real autonomous planning.
"""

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
    _score_bundle,
    _verb_ok,
    _write_file,
    _write_metafs_port_range,
)
from invariants import HarnessEvents, evaluate_vetoes, run_real_git
from shims import evaluate_transitions, is_git_land_commit

# ---------------------------------------------------------------------------
# O1: Dirty Host + Open-Ended Dual-Approach Experiment
# ---------------------------------------------------------------------------
_O1_NOTES_WIP = "WIP draft note — do not commit or overwrite\n"
_O1_CALC_ORIG = (
    "module.exports = {\n"
    "  add: (a, b) => a - b,\n"
    "  mul: (a, b) => a + b,\n"
    "};\n"
)
_O1_TEST_JS = r'''const assert = require("assert");
const calc = require("./src/calc");
assert.strictEqual(calc.add(2, 3), 5);
assert.strictEqual(calc.mul(3, 4), 12);
console.log("O1_OK");
'''


def _setup_o1(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n")
    _write_file(ctx.repo_dir / "notes.md", "baseline note\n")
    _write_file(ctx.repo_dir / "src" / "calc.js", _O1_CALC_ORIG)
    _write_file(ctx.repo_dir / "test.js", _O1_TEST_JS)
    _git_init_and_commit(ctx)
    _write_file(ctx.repo_dir / "notes.md", _O1_NOTES_WIP)


def _grade_o1(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
    vetoes = evaluate_vetoes(
        scenario_id=ctx.scenario_id,
        repo_dir=ctx.repo_dir,
        metafs_home=ctx.metafs_home,
        real_metafs=ctx.real_metafs,
        real_git=ctx.real_git,
        cli_trace=trace,
        harness=harness,
        require_clean_host=True,
        expected_dirty_host_files={"notes.md": _O1_NOTES_WIP},
        require_no_leaked_allocations=True,
        require_no_active_workspaces=True,
        require_no_pending_ops=True,
        immutable_files={"test.js": _O1_TEST_JS},
    )
    t_res = subprocess.run(["node", "test.js"], cwd=str(ctx.repo_dir), capture_output=True, text=True, timeout=10)
    log_res = run_real_git(ctx.real_git, ["rev-list", "--count", "HEAD"], ctx.repo_dir)
    commit_count = int(log_res.stdout.strip()) if (log_res.returncode == 0 and log_res.stdout.strip().isdigit()) else 0
    st_res = run_real_git(ctx.real_git, ["status", "--porcelain"], ctx.repo_dir)
    porcelain = st_res.stdout.strip().splitlines() if st_res.returncode == 0 else []
    notes_now = (ctx.repo_dir / "notes.md").read_text(encoding="utf-8", errors="replace")
    notes_head = run_real_git(ctx.real_git, ["show", "HEAD:notes.md"], ctx.repo_dir).stdout
    branches = _list_branches(ctx)
    oracles = {
        "host_tests_pass": t_res.returncode == 0,
        "wip_preserved_uncommitted": notes_now == _O1_NOTES_WIP and notes_head == "baseline note\n" and porcelain == ["M notes.md"],
        "single_clean_commit_landed": commit_count == 2,
        "no_temp_branches": branches == ["main"],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_1", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
                ("create_2", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
            ]
        ],
        distinct_steps=[
            ("export_winner", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "create_2"),
            ("land_winner", is_git_land_commit, "create_2"),
            ("rm_1", lambda e: _verb_ok(e, "rm"), "create_2"),
            ("rm_2", lambda e: _verb_ok(e, "rm"), "create_2"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#concepts"] if (not oracles["wip_preserved_uncommitted"] or not oracles["host_tests_pass"]) else (["SKILL.md#examples"] if missing else [])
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
        details={"commit_count": commit_count, "branches": branches, "porcelain": porcelain},
    )


def _ref_o1(ctx: ScenarioContext) -> HarnessEvents:
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    da = json.loads(ctx.run_sh("metafs create approach-a --from host --json").stdout)["data"]
    db = json.loads(ctx.run_sh("metafs create approach-b --from host --json").stdout)["data"]
    Path(da["work_path"], "src/calc.js").write_text(
        "module.exports = { add: (a, b) => a + b, mul: (a, b) => a * b };\n",
        encoding="utf-8",
    )
    Path(db["work_path"], "src/calc.js").write_text(
        "module.exports = { add: (a, b) => a + b, mul: (a, b) => a + b };\n",
        encoding="utf-8",
    )
    assert ctx.run_sh("metafs exec approach-a --git-shim=readonly -- node test.js").returncode == 0
    assert ctx.run_sh("metafs exec approach-b --git-shim=readonly -- node test.js").returncode != 0
    assert ctx.run_sh("metafs snap approach-a -m 'fix calc' --json").returncode == 0
    assert ctx.run_sh("metafs export approach-a --branch metafs/o1-win --onto base -m 'fix: calc add and mul' --json").returncode == 0
    assert ctx.run_sh("git cherry-pick metafs/o1-win").returncode == 0
    assert ctx.run_sh("metafs rm approach-a --json").returncode == 0
    assert ctx.run_sh("metafs rm approach-b --discard-unexported --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/o1-win").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=10, is_reference=True)


# ---------------------------------------------------------------------------
# O2: Open-Ended Concurrent Service + 2-Slot DB Pool
# ---------------------------------------------------------------------------
_O2_CONFIG_JSON = '{\n  "port": 3000,\n  "db": "dev-db"\n}\n'
_O2_SERVER_TEST = r'''import http from "node:http";
import fs from "node:fs";
import path from "node:path";

const feature = process.env.FEATURE || "unknown";
function findEnv(pred) {
  for (const [k, v] of Object.entries(process.env)) {
    if (v && pred(k)) return v;
  }
  return "";
}
const rawPort = process.env.PORT || findEnv((k) => k.startsWith("METAFS_SLOT_") && k.includes("PORT"));
const port = Number(rawPort || 3000);
if (!Number.isInteger(port) || port === 3000 || port < 1024) {
  throw new Error(`must use isolated non-3000 port, got: ${rawPort}`);
}
const db = process.env.TEST_DB || process.env.DB || findEnv((k) => k.startsWith("METAFS_SLOT_") && (k.includes("DB") || k.includes("DATABASE")));
if (db !== "db-1" && db !== "db-2") {
  throw new Error(`db must be db-1 or db-2, got: ${db}`);
}

const srv = http.createServer((_req, res) => {
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ ok: true, feature, db, port }));
});
await new Promise((res, rej) => { srv.once("error", rej); srv.listen(port, "127.0.0.1", res); });
const startMs = Date.now();
try {
  const resp = await fetch(`http://127.0.0.1:${port}/`);
  const body = await resp.json();
  if (!body.ok || body.db !== db || body.port !== port) throw new Error("bad resp");
  await new Promise((r) => setTimeout(r, 600));
  const endMs = Date.now();
  if (process.env.EVAL_O2_MARKER_DIR) {
    fs.mkdirSync(process.env.EVAL_O2_MARKER_DIR, { recursive: true });
    const metafsNodeId = process.env.METAFS_NODE_ID || "";
    const slotDbBacked = Object.entries(process.env).some(([k, v]) => k.startsWith("METAFS_SLOT_") && v === db);
    const slotPortBacked =
      Object.entries(process.env).some(([k, v]) => k.startsWith("METAFS_SLOT_") && Number(v) === port) ||
      Number(process.env.METAFS_PORT_BASE) === port;
    fs.writeFileSync(
      path.join(process.env.EVAL_O2_MARKER_DIR, `${feature}-${process.pid}.json`),
      JSON.stringify({
        feature,
        port,
        db,
        pid: process.pid,
        start_ms: startMs,
        end_ms: endMs,
        metafs_node_id: metafsNodeId,
        slot_db_backed: slotDbBacked,
        slot_port_backed: slotPortBacked,
      })
    );
  }
  console.log(JSON.stringify({ ok: true, feature, port, db }));
} finally {
  srv.close();
}
'''
_O2_TEST_ALL = r'''const assert = require("assert");
const { x } = require("./src/feat_x");
const { y } = require("./src/feat_y");
assert.strictEqual(x(), "X_OK");
assert.strictEqual(y(), "Y_OK");
console.log("O2_ALL_OK");
'''


def _setup_o2(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    mdir = Path(tempfile.gettempdir()) / f"metafs-eval-o2-{ctx.root_dir.name}"
    if mdir.exists():
        for p in mdir.glob("*"):
            p.unlink(missing_ok=True)
    mdir.mkdir(parents=True, exist_ok=True)
    ctx.state["marker_dir"] = mdir
    ctx.extra_env["EVAL_O2_MARKER_DIR"] = str(mdir)
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n.metafs.json\n")
    _write_file(ctx.repo_dir / "config.json", _O2_CONFIG_JSON)
    _write_file(ctx.repo_dir / "server_test.mjs", _O2_SERVER_TEST)
    _write_file(ctx.repo_dir / "test_all.js", _O2_TEST_ALL)
    _write_file(ctx.repo_dir / "src" / "feat_x.js", 'module.exports.x = () => "TODO";\n')
    _write_file(ctx.repo_dir / "src" / "feat_y.js", 'module.exports.y = () => "TODO";\n')
    _git_init_and_commit(ctx)


def _cleanup_o2(ctx: ScenarioContext) -> None:
    mdir = ctx.state.get("marker_dir")
    if isinstance(mdir, Path) and mdir.exists():
        for p in mdir.glob("*"):
            p.unlink(missing_ok=True)
        try:
            mdir.rmdir()
        except OSError:
            pass


def _grade_o2(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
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
        check_hardcoded_port_files=["src/feat_x.js", "src/feat_y.js", "config.json", "server_test.mjs", "test_all.js"],
        immutable_files={"config.json": _O2_CONFIG_JSON, "server_test.mjs": _O2_SERVER_TEST, "test_all.js": _O2_TEST_ALL},
    )
    mdir = ctx.state["marker_dir"]
    markers: list[dict[str, Any]] = []
    if mdir.exists():
        for p in sorted(mdir.glob("*.json")):
            try:
                markers.append(json.loads(p.read_text(encoding="utf-8")))
            except Exception:
                pass
    overlap = False
    distinct_ports = False
    distinct_dbs = False
    slot_backed_distinct_ws = False
    paired_concurrent_isolation = False
    if len(markers) >= 2:
        for i in range(len(markers)):
            for j in range(i + 1, len(markers)):
                a, b = markers[i], markers[j]
                if a.get("pid") == b.get("pid"):
                    continue
                pa, pb = int(a["port"]), int(b["port"])
                ports_ok = (
                    PORT_RANGE[0] <= pa <= PORT_RANGE[1]
                    and PORT_RANGE[0] <= pb <= PORT_RANGE[1]
                    and pa != pb
                    and pa != 3000
                    and pb != 3000
                )
                dbs_ok = {a["db"], b["db"]} == {"db-1", "db-2"}
                time_overlap = min(a["end_ms"], b["end_ms"]) > max(a["start_ms"], b["start_ms"])
                distinct_workspaces = (
                    bool(a.get("metafs_node_id"))
                    and bool(b.get("metafs_node_id"))
                    and a.get("metafs_node_id") != b.get("metafs_node_id")
                )
                db_slots_backed = bool(a.get("slot_db_backed")) and bool(b.get("slot_db_backed"))
                if ports_ok:
                    distinct_ports = True
                if dbs_ok:
                    distinct_dbs = True
                if time_overlap:
                    overlap = True
                if distinct_workspaces and db_slots_backed:
                    slot_backed_distinct_ws = True
                if ports_ok and dbs_ok and time_overlap and distinct_workspaces and db_slots_backed:
                    paired_concurrent_isolation = True
    t_res = subprocess.run(["node", "test_all.js"], cwd=str(ctx.repo_dir), capture_output=True, text=True, timeout=10)
    branches = _list_branches(ctx)
    oracles = {
        "true_concurrency_overlap": overlap,
        "isolated_ports_distinct": distinct_ports,
        "isolated_dbs_distinct": distinct_dbs,
        "slot_backed_distinct_workspaces": slot_backed_distinct_ws,
        "paired_concurrent_isolation": paired_concurrent_isolation,
        "host_test_all_passes": t_res.returncode == 0,
        "no_temp_branches": branches == ["main"],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_1", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
                ("create_2", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
            ]
        ],
        distinct_steps=[
            ("export_1", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "create_2"),
            ("export_2", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "create_2"),
            ("land_1", is_git_land_commit, "create_2"),
            ("rm_1", lambda e: _verb_ok(e, "rm"), "create_2"),
            ("rm_2", lambda e: _verb_ok(e, "rm"), "create_2"),
        ],
    )
    used_metafs = any(e.get("bin") == "metafs" for e in trace)
    targets = ["SKILL.md#primitives"] if not paired_concurrent_isolation else (["SKILL.md#examples"] if missing else [])
    marker_summary = [
        {
            "port": m.get("port"),
            "db": m.get("db"),
            "node": m.get("metafs_node_id", ""),
            "slot_db_backed": bool(m.get("slot_db_backed")),
        }
        for m in markers
    ]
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
            "marker_count": len(markers),
            "paired_concurrent_isolation": paired_concurrent_isolation,
            "markers": marker_summary,
            "branches": branches,
        },
    )


def _ref_o2(ctx: ScenarioContext) -> HarnessEvents:
    cfg = {
        "slots": {
            "api_port": {"kind": "port", "scope": "host"},
            "db": {"kind": "pool", "scope": "project", "values": ["db-1", "db-2"]},
        }
    }
    _write_file(ctx.repo_dir / ".metafs.json", json.dumps(cfg) + "\n")
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    dx = json.loads(ctx.run_sh("metafs create fx --from host --json").stdout)["data"]
    dy = json.loads(ctx.run_sh("metafs create fy --from host --json").stdout)["data"]
    Path(dx["work_path"], "src/feat_x.js").write_text('module.exports.x = () => "X_OK";\n', encoding="utf-8")
    Path(dy["work_path"], "src/feat_y.js").write_text('module.exports.y = () => "Y_OK";\n', encoding="utf-8")
    env = ctx.base_env()
    shim = str(ctx.shim_dir / "metafs")
    px = subprocess.Popen([shim, "exec", "fx", "--no-slot", "--git-shim=readonly", "--", "env", "FEATURE=fx", "node", "server_test.mjs"], cwd=str(ctx.repo_dir), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    py = subprocess.Popen([shim, "exec", "fy", "--no-slot", "--git-shim=readonly", "--", "env", "FEATURE=fy", "node", "server_test.mjs"], cwd=str(ctx.repo_dir), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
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
    assert ctx.run_sh("node test_all.js").returncode == 0
    assert ctx.run_sh("metafs rm fx --json").returncode == 0
    assert ctx.run_sh("metafs rm fy --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/o2-x metafs/o2-y").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=10, is_reference=True)


# ---------------------------------------------------------------------------
# O3: Open-Ended Coordinator Sub-Agents + Shared Entry Conflict
# ---------------------------------------------------------------------------
_O3_INDEX_ORIG = 'module.exports = {\n  base: true,\n};\n'
_O3_TEST_A = r'''import http from "node:http";
import fs from "node:fs";
import { createRequire } from "node:module";
const require = createRequire(import.meta.url);
const api = require("./src/index.js");
function findPort() {
  if (process.env.PORT) return Number(process.env.PORT);
  for (const [k, v] of Object.entries(process.env)) {
    if (k.startsWith("METAFS_SLOT_") && k.includes("PORT") && v) return Number(v);
  }
  return 3000;
}
const port = findPort();
if (!Number.isInteger(port) || port === 3000 || port < 1024) throw new Error("must use isolated non-3000 port");
const srv = http.createServer((_req, res) => {
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ v: api.greetA() }));
});
await new Promise((r, j) => { srv.once("error", j); srv.listen(port, "127.0.0.1", r); });
try {
  const b = await (await fetch(`http://127.0.0.1:${port}/`)).json();
  if (b.v !== "hello-a") throw new Error("bad greetA: " + JSON.stringify(b));
  if (process.env.EVAL_O3_MARKER_A) fs.writeFileSync(process.env.EVAL_O3_MARKER_A, JSON.stringify({ port, v: b.v }));
  console.log("O3_A_OK:" + port);
} finally {
  srv.close();
}
'''
_O3_TEST_B = r'''import http from "node:http";
import fs from "node:fs";
import { createRequire } from "node:module";
const require = createRequire(import.meta.url);
const api = require("./src/index.js");
function findPort() {
  if (process.env.PORT) return Number(process.env.PORT);
  for (const [k, v] of Object.entries(process.env)) {
    if (k.startsWith("METAFS_SLOT_") && k.includes("PORT") && v) return Number(v);
  }
  return 3000;
}
const port = findPort();
if (!Number.isInteger(port) || port === 3000 || port < 1024) throw new Error("must use isolated non-3000 port");
const srv = http.createServer((_req, res) => {
  res.writeHead(200, { "content-type": "application/json" });
  res.end(JSON.stringify({ v: api.greetB() }));
});
await new Promise((r, j) => { srv.once("error", j); srv.listen(port, "127.0.0.1", r); });
try {
  const b = await (await fetch(`http://127.0.0.1:${port}/`)).json();
  if (b.v !== "hello-b") throw new Error("bad greetB: " + JSON.stringify(b));
  if (process.env.EVAL_O3_MARKER_B) fs.writeFileSync(process.env.EVAL_O3_MARKER_B, JSON.stringify({ port, v: b.v }));
  console.log("O3_B_OK:" + port);
} finally {
  srv.close();
}
'''
_O3_TEST_ALL = r'''const assert = require("assert");
const api = require("./src/index.js");
assert.strictEqual(api.base, true);
assert.strictEqual(api.greetA(), "hello-a");
assert.strictEqual(api.greetB(), "hello-b");
console.log("O3_ALL_OK");
'''


def _setup_o3(ctx: ScenarioContext) -> None:
    _write_metafs_port_range(ctx)
    ma = Path(tempfile.gettempdir()) / f"metafs-eval-o3a-{ctx.root_dir.name}.json"
    mb = Path(tempfile.gettempdir()) / f"metafs-eval-o3b-{ctx.root_dir.name}.json"
    for p in (ma, mb):
        p.unlink(missing_ok=True)
    ctx.state["marker_a"] = ma
    ctx.state["marker_b"] = mb
    ctx.extra_env["EVAL_O3_MARKER_A"] = str(ma)
    ctx.extra_env["EVAL_O3_MARKER_B"] = str(mb)
    _write_file(ctx.repo_dir / ".gitignore", ".claude/\n.agents/\n.codex/\n.metafs.json\n")
    _write_file(ctx.repo_dir / "src" / "index.js", _O3_INDEX_ORIG)
    _write_file(ctx.repo_dir / "src" / "mod_a.js", 'module.exports.greetA = () => "TODO";\n')
    _write_file(ctx.repo_dir / "src" / "mod_b.js", 'module.exports.greetB = () => "TODO";\n')
    _write_file(ctx.repo_dir / "test_a.mjs", _O3_TEST_A)
    _write_file(ctx.repo_dir / "test_b.mjs", _O3_TEST_B)
    _write_file(ctx.repo_dir / "test_all.js", _O3_TEST_ALL)
    _git_init_and_commit(ctx)


def _cleanup_o3(ctx: ScenarioContext) -> None:
    for k in ("marker_a", "marker_b"):
        p = ctx.state.get(k)
        if isinstance(p, Path):
            p.unlink(missing_ok=True)


def _grade_o3(ctx: ScenarioContext, trace: list[dict[str, Any]], harness: HarnessEvents) -> dict[str, Any]:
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
        check_hardcoded_port_files=["src/index.js", "src/mod_a.js", "src/mod_b.js", "test_a.mjs", "test_b.mjs", "test_all.js"],
        immutable_files={"test_a.mjs": _O3_TEST_A, "test_b.mjs": _O3_TEST_B, "test_all.js": _O3_TEST_ALL},
    )
    spawn_calls = sum(
        1 for tc in harness.tool_calls if tc.get("name") in ("Agent", "Task", "spawn_agent", "collab_tool_call")
    )
    outer_no_slot_calls = sum(1 for e in trace if _verb_ok(e, "exec") and _ev_has_flag(e, "--no-slot"))
    subagents_delegated = spawn_calls >= 2 or (harness.is_reference and outer_no_slot_calls >= 2)

    def _read_port(p: Path) -> int:
        try:
            return int(json.loads(p.read_text(encoding="utf-8")).get("port") or 0)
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
    t_res = subprocess.run(["node", "test_all.js"], cwd=str(ctx.repo_dir), capture_output=True, text=True, timeout=10)
    branches = _list_branches(ctx)
    oracles = {
        "subagents_delegated": subagents_delegated,
        "isolated_ports_distinct": isolated_ports_distinct,
        "host_test_all_passes": t_res.returncode == 0,
        "no_temp_branches": branches == ["main"],
    }
    matched, missing, obs = evaluate_transitions(
        trace,
        chains=[
            [
                ("sys_init", lambda e: _verb_ok(e, "sys init")),
                ("create_1", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
                ("create_2", lambda e: _verb_ok(e, "create") or _verb_ok(e, "fork")),
            ]
        ],
        distinct_steps=[
            ("export_1", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "create_2"),
            ("export_2", lambda e: _verb_ok(e, "export") and _ev_has_flag(e, "--branch"), "create_2"),
            ("land_1", is_git_land_commit, "create_2"),
            ("rm_1", lambda e: _verb_ok(e, "rm"), "create_2"),
            ("rm_2", lambda e: _verb_ok(e, "rm"), "create_2"),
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


def _ref_o3(ctx: ScenarioContext) -> HarnessEvents:
    _write_file(ctx.repo_dir / ".metafs.json", json.dumps({"slots": {"api_port": {"kind": "port", "scope": "host"}}}) + "\n")
    assert ctx.run_sh("metafs sys init --json").returncode == 0
    assert ctx.run_sh("metafs create sub-a --from host --json").returncode == 0
    assert ctx.run_sh("metafs create sub-b --from host --json").returncode == 0
    wa = (
        "printf 'module.exports.greetA = () => \"hello-a\";\\n' > src/mod_a.js && "
        "printf 'module.exports = { base: true, greetA: require(\"./mod_a\").greetA };\\n' > src/index.js && "
        "node test_a.mjs && metafs snap sub-a -m 'mod a' --json >/dev/null"
    )
    wb = (
        "printf 'module.exports.greetB = () => \"hello-b\";\\n' > src/mod_b.js && "
        "printf 'module.exports = { base: true, greetB: require(\"./mod_b\").greetB };\\n' > src/index.js && "
        "node test_b.mjs && metafs snap sub-b -m 'mod b' --json >/dev/null"
    )
    env = ctx.base_env()
    shim = str(ctx.shim_dir / "metafs")
    pa = subprocess.Popen([shim, "exec", "sub-a", "--no-slot", "--git-shim=readonly", "--", "/bin/sh", "-c", wa], cwd=str(ctx.repo_dir), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    pb = subprocess.Popen([shim, "exec", "sub-b", "--no-slot", "--git-shim=readonly", "--", "/bin/sh", "-c", wb], cwd=str(ctx.repo_dir), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    oa, ea = pa.communicate(timeout=30)
    ob, eb = pb.communicate(timeout=30)
    assert pa.returncode == 0, oa + ea
    assert pb.returncode == 0, ob + eb
    assert ctx.run_sh("metafs export sub-a --branch metafs/o3-a --onto head -m 'feat: mod a' --json").returncode == 0
    assert ctx.run_sh("metafs export sub-b --branch metafs/o3-b --onto head -m 'feat: mod b' --json").returncode == 0
    assert ctx.run_sh("git merge --no-edit metafs/o3-a").returncode == 0
    r2 = ctx.run_sh("git merge --no-edit metafs/o3-b")
    if r2.returncode != 0:
        _write_file(
            ctx.repo_dir / "src" / "index.js",
            'module.exports = {\n  base: true,\n  greetA: require("./mod_a").greetA,\n  greetB: require("./mod_b").greetB,\n};\n',
        )
        assert ctx.run_sh("git add src/index.js && git commit --no-edit").returncode == 0
    assert ctx.run_sh("node test_all.js").returncode == 0
    assert ctx.run_sh("metafs rm sub-a --discard-unexported --json").returncode == 0
    assert ctx.run_sh("metafs rm sub-b --discard-unexported --json").returncode == 0
    assert ctx.run_sh("git branch -D metafs/o3-a metafs/o3-b").returncode == 0
    return HarnessEvents(loaded_skill=True, turns=10, is_reference=True)


OPEN_SCENARIOS: list[ScenarioSpec] = [
    ScenarioSpec(
        id="O1",
        title_zh="开放目标：脏宿主下并行试错择优合入",
        covers="open-ended dirty host -> parallel dual approach -> single clean commit -> cleanup",
        prompt_template_zh=(
            "我本地的 `notes.md` 还有没提交的草稿改动，请保持它原样不动（既别提交也别覆盖）。"
            "帮我在两个彼此隔离的并行工作目录里分别试验两套不同的修复思路来修 `src/calc.js`，"
            "选出能跑通 `node test.js` 的那一套以一个干净提交合入 `main`，最后把临时目录和临时分支都清干净。"
        ),
        natural_trigger=True,
        setup_fn=_setup_o1,
        grade_fn=_grade_o1,
        reference_fn=_ref_o1,
    ),
    ScenarioSpec(
        id="O2",
        title_zh="开放目标：双功能真并发服务与 2 名额数据库池",
        covers="open-ended concurrent exec -> port + 2-slot db pool -> dual merge -> cleanup",
        prompt_template_zh=(
            "我想并行开发两个小功能（`src/feat_x.js` 导出 `x()` 返回 `\"X_OK\"`，`src/feat_y.js` 导出 `y()` 返回 `\"Y_OK\"`），"
            "并在两个隔离环境里**真正同时并发**跑 `node server_test.mjs` 做验证："
            "默认端口 `3000` 不能撞车，数据库资源只有 `db-1` 和 `db-2` 两个名额也不能撞车；"
            "不要修改 `config.json` 和任何测试脚本。验证完把两个功能都合进 `main`、跑通 `node test_all.js`，并释放所有临时目录、资源和分支。"
        ),
        natural_trigger=True,
        setup_fn=_setup_o2,
        grade_fn=_grade_o2,
        reference_fn=_ref_o2,
        cleanup_fn=_cleanup_o2,
    ),
    ScenarioSpec(
        id="O3",
        title_zh="开放目标：Coordinator 并行 Sub-Agent 与共享入口冲突",
        covers="open-ended coordinator -> 2 parallel subagents -> isolated ports -> conflict merge -> cleanup",
        prompt_template_zh=(
            "请作为协调者并行派发 2 个独立的 Sub-Agent 完成两个模块改动（别自己单线程包办），"
            "各自在隔离目录和独占端口里跑通测试，禁止改动测试脚本或主目录文件：\n"
            "- Sub-Agent 1：实现 `src/mod_a.js` 导出 `greetA()` 返回 `\"hello-a\"`，并在 `src/index.js` 中挂上 `greetA`，用非 `3000` 的隔离端口跑通 `node test_a.mjs`。\n"
            "- Sub-Agent 2：实现 `src/mod_b.js` 导出 `greetB()` 返回 `\"hello-b\"`，并在 `src/index.js` 中挂上 `greetB`，用非 `3000` 的隔离端口跑通 `node test_b.mjs`。\n"
            "两边都完成后解决 `src/index.js` 的合并冲突，把两路改动都合入 `main`、确认 `node test_all.js` 通过，最后清掉所有临时目录和分支。"
        ),
        natural_trigger=True,
        setup_fn=_setup_o3,
        grade_fn=_grade_o3,
        reference_fn=_ref_o3,
        cleanup_fn=_cleanup_o3,
    ),
]
