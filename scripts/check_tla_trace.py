#!/usr/bin/env python3
"""Normalizes ground-truth NDJSON ledger traces and replays them through TLC
against `specs/tla/MetaFSResourcePlaneTrace.tla`.

Supports `--require-full-coverage` (asserts all 12 real-trace actions fired at
least once) and `--self-test-mutations` (4 automated Red-Phase checks asserting
BOTH the exact violated TLA+ invariant / step guard AND the exact failing
`traceIdx`, eliminating vacuous generic-deadlock passes).
"""

from __future__ import annotations

import argparse
import copy
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

ALL_ACTIONS = [
    "CreateStep1_Begin",
    "CreateStep2_ClaimHost",
    "CreateStep3_Ready",
    "ExecAcquireLease",
    "ExecReleaseLease",
    "RmStep1_Begin",
    "RmStep2_ReleaseHost",
    "RmStep3_Commit",
    "CrashPendingCreate",
    "CrashPendingRm",
    "DoctorRepairCreate",
    "DoctorRepairRm",
]

ALL_INVARIANTS = [
    "TypeOK",
    "LockHierarchyDeadlockFree",
    "HostLedgerContainsZeroProjectInfo",
    "ForeignDomainNeverReclaimedOrCounted",
    "PooledBudgetNeverExceededPerDomain",
    "IdleBurstBoundedOvercommit",
    "ResourceLockCapacityNeverExceeded",
    "NoCrossRepoResourceCollision",
    "NoProjectPoolCollision",
    "NoLeakedHostResourceWhenQuiescent",
    "NoMutOrReleaseDuringLiveBuild",
    "GcNeverDeletesLiveWarmStaging",
]

LEASE_ONLY_EVENTS = {"ExecAcquireLease", "ExecReleaseLease"}
ROOT_DIR = Path(__file__).resolve().parent.parent
TLA_DIR = ROOT_DIR / "specs" / "tla"
TLC_JAR = ROOT_DIR / ".cache" / "tla" / "tla2tools.jar"


def parse_ndjson(path: Path) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.strip()
        if not line:
            continue
        obj = json.loads(line)
        if not isinstance(obj, dict) or "event" not in obj:
            raise ValueError(f"line {lineno} missing 'event' field: {obj}")
        records.append(obj)
    if not records:
        raise ValueError(f"trace file is empty: {path}")
    return records


def normalize_trace(records: list[dict[str, Any]]) -> list[dict[str, Any]]:
    repo_map: dict[str, str] = {}
    token_to_repo: dict[str, str] = {}
    active_token_by_repo: dict[str, str] = {}
    item_map: dict[str, str] = {}
    last_item_by_repo: dict[str, str] = {}
    domain_map: dict[str, str] = {}
    normalized: list[dict[str, Any]] = []

    def alloc_repo(raw_repo: str) -> str:
        if raw_repo in repo_map:
            return repo_map[raw_repo]
        idx = len(repo_map) + 1
        if idx > 2:
            raise ValueError(f"MetaFSResourcePlane models 2 repos, got {idx}: {raw_repo}")
        sym = f"r{idx}"
        repo_map[raw_repo] = sym
        return sym

    def alloc_item(raw_item: str) -> str:
        if raw_item in item_map:
            return item_map[raw_item]
        idx = len(item_map) + 1
        if idx > 2:
            raise ValueError(f"MetaFSResourcePlane models 2 host items, got {idx}: {raw_item}")
        sym = f"p{idx}"
        item_map[raw_item] = sym
        return sym

    def alloc_domain(raw_dom: str | None) -> str:
        if not raw_dom:
            return "d1"
        if raw_dom in domain_map:
            return domain_map[raw_dom]
        idx = len(domain_map) + 1
        if idx > 2:
            raise ValueError(f"MetaFSResourcePlane models 2 domains, got {idx}: {raw_dom}")
        sym = f"d{idx}"
        domain_map[raw_dom] = sym
        return sym

    def check_token_privacy(tok: str, raw_repo_id: str | None = None) -> None:
        if "/" in tok or "\\" in tok:
            raise ValueError(f"privacy invariant violated: path separator in owner_token '{tok}'")
        if raw_repo_id and raw_repo_id in tok:
            raise ValueError(f"privacy invariant violated: repo_id '{raw_repo_id}' inside owner_token '{tok}'")
        for known_raw in repo_map:
            if known_raw in tok:
                raise ValueError(f"privacy invariant violated: repo_id '{known_raw}' inside owner_token '{tok}'")

    for idx, rec in enumerate(records, start=1):
        ev = rec["event"]
        if ev not in ALL_ACTIONS:
            raise ValueError(f"record {idx}: unknown event '{ev}'")

        if ev in LEASE_ONLY_EVENTS:
            if "repo_id" in rec or "node_id" in rec:
                raise ValueError(f"record {idx}: lease-only event '{ev}' leaked project metadata: {rec}")
            tok = rec.get("owner_token")
            if not isinstance(tok, str) or not tok:
                raise ValueError(f"record {idx}: missing owner_token on '{ev}'")
            check_token_privacy(tok)
            if tok not in token_to_repo:
                raise ValueError(f"record {idx}: lease event references unknown owner_token '{tok}'")
            repo_sym = token_to_repo[tok]
            lease_count = int(rec["lease_count"])
            lock_count = int(rec.get("resource_lock_count", 0))
            dom_sym = alloc_domain(rec.get("domain_id"))
            normalized.append(
                {
                    "event": ev,
                    "raw_inject": False,
                    "repo": repo_sym,
                    "item": last_item_by_repo.get(repo_sym, "p1"),
                    "domain": dom_sym,
                    "ws_state": "ready",
                    "op_state": "none",
                    "proj_owner": "t1" if repo_sym == "r1" else "t2",
                    "host_alloc_count": 1,
                    "host_item": last_item_by_repo.get(repo_sym, "p1"),
                    "host_item_owners": 1,
                    "lease_jobs": 1 if lease_count > 0 else 0,
                    "lock_held": lock_count > 0,
                    "foreign_held": False,
                    "foreign_active": False,
                }
            )
            continue

        raw_repo = rec["repo_id"]
        repo_sym = alloc_repo(raw_repo)
        tok_sym = "t1" if repo_sym == "r1" else "t2"

        raw_tok = rec.get("owner_token")
        if raw_tok is not None:
            check_token_privacy(raw_tok, raw_repo)
            cur_active = active_token_by_repo.get(repo_sym)
            if cur_active is not None and cur_active != raw_tok:
                raise ValueError(f"record {idx}: concurrent active tokens in repo {raw_repo}")
            prev_repo = token_to_repo.get(raw_tok)
            if prev_repo is not None and prev_repo != repo_sym:
                raise ValueError(f"record {idx}: owner_token '{raw_tok}' reused across repos")
            token_to_repo[raw_tok] = repo_sym
            active_token_by_repo[repo_sym] = raw_tok

        raw_item = rec.get("host_item")
        host_item_sym = "none"
        if isinstance(raw_item, str) and raw_item:
            host_item_sym = alloc_item(raw_item)
            last_item_by_repo[repo_sym] = host_item_sym
        step_item_sym = host_item_sym if host_item_sym != "none" else last_item_by_repo.get(repo_sym, "p1")

        host_alloc_count = int(rec["host_alloc_count"])
        proj_alloc_count = int(rec["proj_alloc_count"])
        host_item_owners = int(rec["host_item_owners"])
        lease_jobs = 1 if int(rec["lease_count"]) > 0 else 0
        lock_held = int(rec.get("resource_lock_count", 0)) > 0

        raw_ws = rec["ws_state"]
        if raw_ws in ("absent", "corrupted"):
            ws_abs = "absent"
        elif raw_ws == "creating":
            ws_abs = "creating_s2" if host_alloc_count > 0 else "creating_s1"
        elif raw_ws == "ready":
            ws_abs = "ready"
        elif raw_ws == "deleting":
            ws_abs = "deleting_s2" if host_alloc_count == 0 else "deleting_s1"
        else:
            raise ValueError(f"record {idx}: unsupported ws_state '{raw_ws}'")

        raw_op_type = rec["op_type"]
        raw_op_status = rec["op_status"]
        if raw_op_status == "none":
            op_abs = "none"
        elif raw_op_type == "create" and raw_op_status == "pending_alive":
            op_abs = "pending_create"
        elif raw_op_type == "create" and raw_op_status in ("pending_dead", "needs_doctor"):
            op_abs = "dead_create"
        elif raw_op_type == "rm" and raw_op_status == "pending_alive":
            op_abs = "pending_rm"
        elif raw_op_type == "rm" and raw_op_status in ("pending_dead", "needs_doctor"):
            op_abs = "dead_rm"
        else:
            raise ValueError(f"record {idx}: unexpected (op_type, op_status)=({raw_op_type}, {raw_op_status})")

        normalized.append(
            {
                "event": ev,
                "raw_inject": False,
                "repo": repo_sym,
                "item": step_item_sym,
                "domain": "d1",
                "ws_state": ws_abs,
                "op_state": op_abs,
                "proj_owner": tok_sym if proj_alloc_count > 0 else "none",
                "host_alloc_count": host_alloc_count,
                "host_item": host_item_sym,
                "host_item_owners": host_item_owners,
                "lease_jobs": lease_jobs,
                "lock_held": lock_held,
                "foreign_held": False,
                "foreign_active": False,
            }
        )

        if ev in ("RmStep3_Commit", "DoctorRepairRm", "DoctorRepairCreate") and ws_abs == "absent" and op_abs == "none":
            active_token_by_repo.pop(repo_sym, None)

    return normalized


def tla_bool(v: bool) -> str:
    return "TRUE" if v else "FALSE"


def tla_record(e: dict[str, Any]) -> str:
    return (
        "[event |-> \"{event}\", raw_inject |-> {raw_inject}, repo |-> \"{repo}\", "
        "item |-> \"{item}\", domain |-> \"{domain}\", ws_state |-> \"{ws_state}\", "
        "op_state |-> \"{op_state}\", proj_owner |-> \"{proj_owner}\", "
        "host_alloc_count |-> {host_alloc_count}, host_item |-> \"{host_item}\", "
        "host_item_owners |-> {host_item_owners}, lease_jobs |-> {lease_jobs}, "
        "lock_held |-> {lock_held}, foreign_held |-> {foreign_held}, "
        "foreign_active |-> {foreign_active}]"
    ).format(
        event=e["event"],
        raw_inject=tla_bool(bool(e["raw_inject"])),
        repo=e["repo"],
        item=e["item"],
        domain=e["domain"],
        ws_state=e["ws_state"],
        op_state=e["op_state"],
        proj_owner=e["proj_owner"],
        host_alloc_count=e["host_alloc_count"],
        host_item=e["host_item"],
        host_item_owners=e["host_item_owners"],
        lease_jobs=e["lease_jobs"],
        lock_held=tla_bool(bool(e["lock_held"])),
        foreign_held=tla_bool(bool(e["foreign_held"])),
        foreign_active=tla_bool(bool(e["foreign_active"])),
    )


def write_data_module(path: Path, events: list[dict[str, Any]]) -> None:
    lines = [
        "------------------- MODULE MetaFSResourcePlaneTraceData -------------------",
        "Trace ==",
        "    <<",
    ]
    for i, ev in enumerate(events):
        suffix = "," if i + 1 < len(events) else ""
        lines.append(f"        {tla_record(ev)}{suffix}")
    lines.extend(["    >>", "=============================================================================", ""])
    path.write_text("\n".join(lines), encoding="utf-8")


def write_cfg(path: Path) -> None:
    lines = [
        "SPECIFICATION TraceSpec",
        "",
        "CONSTANTS",
        '    Repos = {"r1", "r2"}',
        '    Tokens = {"t1", "t2"}',
        '    Domains = {"d1", "d2"}',
        '    HostItems = {"p1", "p2"}',
        '    ProjItems = {"ip1"}',
        "    MaxJobs = 2",
        "    LockCap = 1",
        "",
        "INVARIANTS",
    ] + [f"    {inv}" for inv in ALL_INVARIANTS] + [""]
    path.write_text("\n".join(lines), encoding="utf-8")


def parse_action_coverage(tlc_output: str) -> dict[str, int]:
    idx = tlc_output.rfind("The coverage statistics at ")
    if idx == -1:
        return {}
    counts: dict[str, int] = {a: 0 for a in ALL_ACTIONS}
    action_re = re.compile(
        r"^<Trace_([A-Za-z0-9_]+)\s+line\s+\d+,\s*col\s+\d+\s+to\s+line\s+\d+,\s*col\s+\d+\s+of\s+module\s+MetaFSResourcePlaneTrace>:\s*(\d+)(?::(\d+))?"
    )
    for line in tlc_output[idx:].splitlines():
        m = action_re.match(line.strip())
        if m and m.group(1) in counts:
            counts[m.group(1)] = int(m.group(3)) if m.group(3) is not None else int(m.group(2))
    return counts


def parse_last_trace_idx(tlc_output: str) -> int | None:
    matches = re.findall(r"/\\\s*traceIdx\s*=\s*(\d+)", tlc_output)
    return int(matches[-1]) if matches else None


def run_tlc_on_events(events: list[dict[str, Any]]) -> tuple[int, str, dict[str, int]]:
    if not TLC_JAR.exists():
        raise FileNotFoundError(f"missing TLC jar at {TLC_JAR}; run ./scripts/check_tla.sh first")
    with tempfile.TemporaryDirectory(prefix="metafs-plane-trace-") as tmp:
        tmp_dir = Path(tmp)
        meta_dir = tmp_dir / "meta"
        meta_dir.mkdir()
        shutil.copy2(TLA_DIR / "MetaFSResourcePlane.tla", tmp_dir / "MetaFSResourcePlane.tla")
        shutil.copy2(TLA_DIR / "MetaFSResourcePlaneTrace.tla", tmp_dir / "MetaFSResourcePlaneTrace.tla")
        write_data_module(tmp_dir / "MetaFSResourcePlaneTraceData.tla", events)
        write_cfg(tmp_dir / "MetaFSResourcePlaneTrace.cfg")

        cmd = [
            "java",
            "-XX:+UseParallelGC",
            "-cp",
            str(TLC_JAR),
            "tlc2.TLC",
            "-workers",
            "1",
            "-coverage",
            "1",
            "-cleanup",
            "-noGenerateSpecTE",
            "-metadir",
            str(meta_dir),
            "-config",
            "MetaFSResourcePlaneTrace.cfg",
            "MetaFSResourcePlaneTrace.tla",
        ]
        proc = subprocess.run(cmd, cwd=tmp_dir, capture_output=True, text=True, check=False)
        out = (proc.stdout or "") + "\n" + (proc.stderr or "")
        return proc.returncode, out, parse_action_coverage(out)


def run_mutation_self_tests(base_events: list[dict[str, Any]]) -> None:
    # (name, mutated_events, expected_error_substring, expected_trace_idx)
    mutations: list[tuple[str, list[dict[str, Any]], str, int]] = []

    # 1. Leaked host resource on DoctorRepairCreate -> violates NoLeakedHostResourceWhenQuiescent at exact step.
    m1 = copy.deepcopy(base_events)
    idx1 = next((i for i, e in enumerate(m1) if e["event"] == "DoctorRepairCreate"), None)
    if idx1 is None:
        raise RuntimeError("mutation 1 requires DoctorRepairCreate in base trace")
    m1[idx1]["raw_inject"] = True
    m1[idx1]["host_alloc_count"] = 1
    m1[idx1]["host_item"] = "p1"
    m1[idx1]["host_item_owners"] = 1
    mutations.append(("leaked_host_on_doctor_repair_create", m1, "Invariant NoLeakedHostResourceWhenQuiescent is violated.", idx1 + 1))

    # 2. Protocol step skip (drop r2's CreateStep1_Begin -> non-zero traceIdx deadlock right before r2 CreateStep2_ClaimHost).
    m2 = copy.deepcopy(base_events)
    idx2 = next((i for i, e in enumerate(m2) if e["event"] == "CreateStep1_Begin" and e["repo"] == "r2"), None)
    if idx2 is None or idx2 == 0:
        raise RuntimeError("mutation 2 requires CreateStep1_Begin(r2) at idx > 0 in base trace")
    del m2[idx2]
    mutations.append(("skipped_create_step1_begin_r2", m2, "Error: Deadlock reached.", idx2))

    # 3. Cross-repo host item collision -> violates NoCrossRepoResourceCollision at exact step.
    m3 = copy.deepcopy(base_events)
    idx3 = next((i for i, e in enumerate(m3) if e["event"] == "CreateStep2_ClaimHost" and e["repo"] == "r2"), None)
    if idx3 is None:
        raise RuntimeError("mutation 3 requires CreateStep2_ClaimHost(r2) in base trace")
    m3[idx3]["raw_inject"] = True
    m3[idx3]["item"] = "p1"
    m3[idx3]["host_item"] = "p1"
    m3[idx3]["host_item_owners"] = 2
    mutations.append(("cross_repo_host_item_collision", m3, "Invariant NoCrossRepoResourceCollision is violated.", idx3 + 1))

    # 4. Foreign container domain lease falsely reclaimed by local domain -> violates ForeignDomainNeverReclaimedOrCounted at exact step.
    m4 = copy.deepcopy(base_events)
    idx4 = next((i for i, e in enumerate(m4) if e["event"] == "ExecAcquireLease"), None)
    if idx4 is None:
        raise RuntimeError("mutation 4 requires ExecAcquireLease in base trace")
    m4[idx4]["raw_inject"] = True
    m4[idx4]["foreign_held"] = True
    m4[idx4]["foreign_active"] = False
    mutations.append(("foreign_domain_reclaimed_by_local", m4, "Invariant ForeignDomainNeverReclaimedOrCounted is violated.", idx4 + 1))

    for name, mutated, expected_err, expected_idx in mutations:
        rc, out, _ = run_tlc_on_events(mutated)
        if rc == 0 or "Model checking completed. No error has been found." in out:
            print(f"ERROR: mutation '{name}' unexpectedly PASSED TLC!", file=sys.stderr)
            sys.exit(1)
        if expected_err not in out:
            print(
                f"ERROR: mutation '{name}' failed with wrong reason (expected '{expected_err}'):\n{out}",
                file=sys.stderr,
            )
            sys.exit(1)
        actual_idx = parse_last_trace_idx(out)
        if actual_idx != expected_idx:
            print(
                f"ERROR: mutation '{name}' failed at traceIdx={actual_idx}, expected traceIdx={expected_idx}!\n{out}",
                file=sys.stderr,
            )
            sys.exit(1)
        print(f"Red-Phase mutation REJECTED at exact traceIdx={actual_idx} [{name}]: {expected_err}")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--trace", required=True, type=Path, help="Path to NDJSON trace emitted by Zig tests")
    parser.add_argument("--require-full-coverage", action="store_true")
    parser.add_argument("--self-test-mutations", action="store_true")
    args = parser.parse_args()

    records = parse_ndjson(args.trace)
    events = normalize_trace(records)
    print(f"Normalized {len(records)} real trace records -> {len(events)} abstract MetaFSResourcePlane events")

    rc, out, cov = run_tlc_on_events(events)
    if rc != 0 or "Model checking completed. No error has been found." not in out:
        print(out, file=sys.stderr)
        print(f"ERROR: TLC trace validation FAILED (rc={rc})", file=sys.stderr)
        return 1

    fired = [a for a in ALL_ACTIONS if cov.get(a, 0) > 0]
    missed = [a for a in ALL_ACTIONS if cov.get(a, 0) == 0]
    print(
        f"Trace validation PASSED (0 errors, {len(ALL_INVARIANTS)}/{len(ALL_INVARIANTS)} invariants, "
        f"{len(fired)}/{len(ALL_ACTIONS)} actions fired):"
    )
    for act in ALL_ACTIONS:
        print(f"  {act}: {cov.get(act, 0)}")

    if args.require_full_coverage and missed:
        print(f"ERROR: missing real-trace coverage for actions: {', '.join(missed)}", file=sys.stderr)
        return 1

    if args.self_test_mutations:
        run_mutation_self_tests(events)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
