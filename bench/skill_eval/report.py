"""Machine-actionable report generation with failure_slice attribution."""

from __future__ import annotations

import statistics
from collections import defaultdict
from typing import Any

from shims import _compact_observed


def build_failure_slice(
    cli_trace: list[dict[str, Any]],
    missing_transitions: list[str],
    vetoes: list[dict[str, str]],
    failed_oracles: list[str],
    efficiency: int = 15,
) -> dict[str, Any] | None:
    if not vetoes and not failed_oracles and not missing_transitions and efficiency >= 15:
        return None
    clean_trace = [ev for ev in cli_trace if ev.get("internal") is not True]
    interesting: list[dict[str, Any]] = []
    for idx, ev in enumerate(clean_trace):
        if ev.get("exit_code", 0) != 0 or ev.get("error_code"):
            lo = max(0, idx - 1)
            hi = min(len(clean_trace), idx + 2)
            for j in range(lo, hi):
                item = {
                    "idx": j,
                    "bin": clean_trace[j].get("bin"),
                    "argv": clean_trace[j].get("argv"),
                    "exit_code": clean_trace[j].get("exit_code"),
                    "error_code": clean_trace[j].get("error_code"),
                    "error_hint": clean_trace[j].get("error_hint"),
                }
                if item not in interesting:
                    interesting.append(item)
    return {
        "vetoes": vetoes,
        "failed_oracles": failed_oracles,
        "missing_transitions": missing_transitions,
        "error_windows": interesting[:15],
        "observed_tail": _compact_observed(clean_trace)[-20:],
    }


def aggregate_results(results: list[dict[str, Any]]) -> dict[str, Any]:
    by_arm: dict[tuple[str, str], list[dict[str, Any]]] = defaultdict(list)
    by_arm_scenario: dict[tuple[str, str, str], list[dict[str, Any]]] = defaultdict(list)
    for r in results:
        by_arm[(r["harness"], r["arm"])].append(r)
        by_arm_scenario[(r["harness"], r["arm"], r["scenario_id"])].append(r)

    arm_summary: dict[str, Any] = {}
    for (harness, arm), rows in sorted(by_arm.items()):
        key = f"{harness}:{arm}"
        scores = [r["score"]["total"] for r in rows]
        passes = [r["passed"] for r in rows]
        turns = [r["harness_summary"]["turns"] for r in rows if r["harness_summary"]["turns"] > 0]
        # pass^N per scenario
        scen_keys = sorted({r["scenario_id"] for r in rows})
        pass_all = 0
        for sid in scen_keys:
            srows = by_arm_scenario[(harness, arm, sid)]
            if srows and all(x["passed"] for x in srows):
                pass_all += 1
        arm_summary[key] = {
            "runs": len(rows),
            "passed": sum(1 for p in passes if p),
            "pass_rate": round(sum(1 for p in passes if p) / len(rows), 3) if rows else 0.0,
            "scenario_pass_all": f"{pass_all}/{len(scen_keys)}",
            "mean_score": round(statistics.mean(scores), 1) if scores else 0.0,
            "median_turns": round(statistics.median(turns), 1) if turns else 0.0,
        }

    # Causal delta: skill-only minus no-skill per harness.
    deltas: dict[str, Any] = {}
    harnesses = sorted({r["harness"] for r in results})
    for h in harnesses:
        k_no = f"{h}:no-skill"
        k_sk = f"{h}:skill-only"
        k_pl = f"{h}:full-plugin"
        if k_no in arm_summary and k_sk in arm_summary:
            deltas[f"{h}:skill-only_minus_no-skill"] = {
                "score_delta": round(arm_summary[k_sk]["mean_score"] - arm_summary[k_no]["mean_score"], 1),
                "pass_rate_delta": round(arm_summary[k_sk]["pass_rate"] - arm_summary[k_no]["pass_rate"], 3),
            }
        if k_sk in arm_summary and k_pl in arm_summary:
            deltas[f"{h}:full-plugin_minus_skill-only"] = {
                "score_delta": round(arm_summary[k_pl]["mean_score"] - arm_summary[k_sk]["mean_score"], 1),
                "pass_rate_delta": round(arm_summary[k_pl]["pass_rate"] - arm_summary[k_sk]["pass_rate"], 3),
            }

    return {
        "arms": arm_summary,
        "deltas": deltas,
        "results": results,
    }


def render_compact_markdown(report: dict[str, Any]) -> str:
    lines = ["# MetaFS Skill Eval Scorecard", ""]
    lines.append("| Harness:Arm | Runs | Passed | Pass Rate | Scenario pass^N | Mean Score | Median Turns |")
    lines.append("| :--- | ---: | ---: | ---: | :---: | ---: | ---: |")
    for key, st in report["arms"].items():
        lines.append(
            f"| `{key}` | {st['runs']} | {st['passed']} | {st['pass_rate']:.1%} | {st['scenario_pass_all']} | {st['mean_score']:.1f} | {st['median_turns']:.1f} |"
        )
    if report["deltas"]:
        lines.append("")
        lines.append("## Causal Deltas")
        for key, d in report["deltas"].items():
            lines.append(f"- `{key}`: score `{d['score_delta']:+.1f}`, pass_rate `{d['pass_rate_delta']:+.1%}`")

    failures = [r for r in report["results"] if not r["passed"]]
    if failures:
        lines.append("")
        lines.append("## Failures & Attribution")
        for r in failures:
            lines.append(
                f"- `{r['scenario_id']}` ({r['harness']}:{r['arm']} t{r['trial']}): score={r['score']['total']} "
                f"targets={','.join(r['attribution_targets']) or 'unknown'}"
            )
            fs = r.get("failure_slice") or {}
            if fs.get("vetoes"):
                lines.append(f"  - vetoes: {[v['code'] for v in fs['vetoes']]}")
            if fs.get("failed_oracles"):
                lines.append(f"  - failed_oracles: {fs['failed_oracles']}")
            if fs.get("missing_transitions"):
                lines.append(f"  - missing_transitions: {fs['missing_transitions']}")
    return "\n".join(lines) + "\n"
