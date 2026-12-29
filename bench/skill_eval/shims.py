"""Transparent PATH shims for recording metafs and git CLI trajectories."""

from __future__ import annotations

import json
import os
import stat
from pathlib import Path
from typing import Any

SHIM_TEMPLATE = r'''#!/usr/bin/env python3
import fcntl
import json
import os
import subprocess
import sys
import time

BIN_NAME = __BIN_NAME__
REAL_BIN = os.environ[__REAL_ENV__]
TRACE_PATH = os.environ.get("METAFS_EVAL_CLI_TRACE", "")


def record(entry: dict) -> None:
    if not TRACE_PATH:
        return
    try:
        os.makedirs(os.path.dirname(TRACE_PATH), exist_ok=True)
        line = json.dumps(entry, ensure_ascii=False) + "\n"
        with open(TRACE_PATH, "a", encoding="utf-8") as fh:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
            fh.write(line)
            fh.flush()
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
    except Exception:
        pass


def _metafs_subcmd(argv: list[str]) -> str:
    i = 0
    while i < len(argv) and argv[i].startswith("-"):
        tok = argv[i]
        if tok in ("--cwd", "-C", "--config") and i + 1 < len(argv):
            i += 2
        else:
            i += 1
    return argv[i] if i < len(argv) else ""


def _is_internal_git_call(argv: list[str]) -> bool:
    if any(a in ("safe.bareRepository=explicit", "core.askPass=") for a in argv):
        return True  # Harness startup git probes (even when diff.autoRefreshIndex=false is also set)
    if any(a == "core.writeCommitGraph=false" for a in argv) and any(a == "diff.autoRefreshIndex=false" for a in argv):
        return False  # User git command forwarded through MetaFS readonly git-shim
    if any(a == "core.fsmonitor=false" for a in argv) and any(a == "core.splitIndex=false" for a in argv):
        return True  # MetaFS internal git subprocesses
    return False


def main() -> int:
    argv = sys.argv[1:]
    cwd = os.getcwd()
    ts_start = int(time.time() * 1000)

    # Pass stdin straight through when not a tty; capture stdout only for metafs JSON inspection.
    if BIN_NAME == "metafs":
        child_env = os.environ.copy()
        if _metafs_subcmd(argv) not in ("exec", "try"):
            child_env["METAFS_EVAL_SUPPRESS_GIT_TRACE"] = "1"
        proc = subprocess.run(
            [REAL_BIN, *argv],
            stdin=sys.stdin,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=child_env,
        )
        ts_end = int(time.time() * 1000)
        sys.stdout.buffer.write(proc.stdout)
        sys.stdout.buffer.flush()
        sys.stderr.buffer.write(proc.stderr)
        sys.stderr.buffer.flush()

        json_ok = None
        error_code = None
        error_hint = None
        command = None
        text = proc.stdout.decode("utf-8", errors="replace").strip()
        if text.startswith("{"):
            try:
                parsed = json.loads(text)
                if isinstance(parsed, dict):
                    json_ok = parsed.get("ok")
                    command = parsed.get("command")
                    err = parsed.get("error")
                    if isinstance(err, dict):
                        error_code = err.get("code")
                        error_hint = err.get("hint")
            except Exception:
                pass
        record(
            {
                "ts_start_ms": ts_start,
                "ts_end_ms": ts_end,
                "bin": BIN_NAME,
                "argv": argv,
                "cwd": cwd,
                "exit_code": proc.returncode,
                "metafs_node_id": os.environ.get("METAFS_NODE_ID"),
                "metafs_lease_mode": os.environ.get("METAFS_LEASE_MODE"),
                "json_ok": json_ok,
                "command": command,
                "error_code": error_code,
                "error_hint": error_hint,
                "internal": False,
            }
        )
        return proc.returncode

    if os.environ.get("METAFS_EVAL_SUPPRESS_GIT_TRACE") == "1":
        os.execv(REAL_BIN, [REAL_BIN, *argv])

    proc = subprocess.run([REAL_BIN, *argv])
    ts_end = int(time.time() * 1000)
    record(
        {
            "ts_start_ms": ts_start,
            "ts_end_ms": ts_end,
            "bin": BIN_NAME,
            "argv": argv,
            "cwd": cwd,
            "exit_code": proc.returncode,
            "metafs_node_id": os.environ.get("METAFS_NODE_ID"),
            "metafs_lease_mode": os.environ.get("METAFS_LEASE_MODE"),
            "json_ok": None,
            "command": None,
            "error_code": None,
            "error_hint": None,
            "internal": _is_internal_git_call(argv),
        }
    )
    return proc.returncode


if __name__ == "__main__":
    raise SystemExit(main())
'''


def install_shims(shim_dir: Path) -> Path:
    """Create executable metafs and git pass-through shims in shim_dir."""
    shim_dir.mkdir(parents=True, exist_ok=True)
    for name, env_key in (("metafs", "METAFS_EVAL_REAL_METAFS"), ("git", "METAFS_EVAL_REAL_GIT")):
        script = SHIM_TEMPLATE.replace("__BIN_NAME__", repr(name)).replace("__REAL_ENV__", repr(env_key))
        dst = shim_dir / name
        dst.write_text(script, encoding="utf-8")
        dst.chmod(dst.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return shim_dir


def load_cli_trace(trace_path: Path, *, include_internal: bool = False) -> list[dict[str, Any]]:
    if not trace_path.exists():
        return []
    events: list[dict[str, Any]] = []
    for raw in trace_path.read_text(encoding="utf-8", errors="replace").splitlines():
        raw = raw.strip()
        if not raw:
            continue
        try:
            obj = json.loads(raw)
        except Exception:
            continue
        if isinstance(obj, dict):
            if not include_internal and obj.get("internal") is True:
                continue
            events.append(obj)
    events.sort(key=lambda e: (int(e.get("ts_start_ms") or 0), int(e.get("ts_end_ms") or 0)))
    return events


def extract_metafs_verb(ev: dict[str, Any]) -> str:
    """Normalize a metafs CLI call into a canonical verb string."""
    if ev.get("bin") != "metafs":
        return ""
    cmd_field = ev.get("command")
    if isinstance(cmd_field, str) and cmd_field.strip():
        return cmd_field.strip()
    argv = [str(a) for a in ev.get("argv", [])]
    # Skip leading global flags without swallowing subcommand verbs on unknown boolean flags.
    i = 0
    while i < len(argv) and argv[i].startswith("-"):
        tok = argv[i]
        if tok in ("--cwd", "-C", "--config") and i + 1 < len(argv):
            i += 2
        else:
            i += 1
    if i >= len(argv):
        if any(a in ("--version", "-V") for a in argv):
            return "--version"
        if any(a in ("--help", "-h") for a in argv):
            return "--help"
        return ""
    first = argv[i]
    if first == "sys" and i + 1 < len(argv):
        return f"sys {argv[i + 1]}"
    return first


def is_git_land_commit(ev: dict[str, Any]) -> bool:
    return (is_git_subcommand(ev, "cherry-pick") or is_git_subcommand(ev, "merge")) and ev.get("exit_code") == 0


def is_git_subcommand(ev: dict[str, Any], subcmd: str) -> bool:
    if ev.get("bin") != "git":
        return False
    argv = [str(a) for a in ev.get("argv", [])]
    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok in ("-C", "-c", "--git-dir", "--work-tree", "--namespace"):
            i += 2
            continue
        if tok.startswith("-"):
            i += 1
            continue
        return tok == subcmd
    return False


def match_transition_subsequence(
    trace: list[dict[str, Any]],
    expected_steps: list[tuple[str, Any]],
) -> tuple[list[str], list[str], list[str]]:
    """Match an ordered subsequence of (label, predicate(event)) against trace.

    Returns (matched_labels, missing_labels, compact_observed_verbs).
    """
    observed: list[str] = []
    for ev in trace:
        if ev.get("bin") == "metafs":
            verb = extract_metafs_verb(ev)
            code = ev.get("error_code")
            observed.append(f"metafs:{verb}" + (f"[{code}]" if code else ""))
        elif ev.get("bin") == "git":
            for cand in ("init", "add", "commit", "cherry-pick", "merge", "gc", "worktree", "branch"):
                if is_git_subcommand(ev, cand):
                    observed.append(f"git:{cand}")
                    break

    matched: list[str] = []
    missing: list[str] = []
    cursor = 0
    for label, pred in expected_steps:
        found = False
        for idx in range(cursor, len(trace)):
            if pred(trace[idx]):
                matched.append(label)
                cursor = idx + 1
                found = True
                break
        if not found:
            missing.append(label)
    return matched, missing, observed


def _compact_observed(trace: list[dict[str, Any]]) -> list[str]:
    observed: list[str] = []
    for ev in trace:
        if ev.get("bin") == "metafs":
            verb = extract_metafs_verb(ev)
            code = ev.get("error_code")
            observed.append(f"metafs:{verb}" + (f"[{code}]" if code else ""))
        elif ev.get("bin") == "git":
            for cand in ("init", "add", "commit", "cherry-pick", "merge", "gc", "worktree", "branch"):
                if is_git_subcommand(ev, cand):
                    observed.append(f"git:{cand}")
                    break
    return observed


def evaluate_transitions(
    trace: list[dict[str, Any]],
    *,
    chains: list[list[tuple[str, Any]]],
    distinct_steps: list[tuple[str, Any, str | None]] | None = None,
) -> tuple[list[str], list[str], list[str]]:
    """Evaluate causal ordered chains plus order-independent distinct post-condition steps.

    Each entry in `distinct_steps` is `(label, predicate, after_label)`.
    Matching indices inside `distinct_steps` are never double-claimed, so put more-specific
    predicates (e.g., `rm --discard-unexported`) before generic ones (`rm`).
    """
    matched: list[str] = []
    missing: list[str] = []
    last_idx_by_label: dict[str, int] = {}

    for chain in chains:
        cursor = 0
        for label, pred in chain:
            found_idx = -1
            for idx in range(cursor, len(trace)):
                if pred(trace[idx]):
                    found_idx = idx
                    break
            if found_idx >= 0:
                matched.append(label)
                last_idx_by_label[label] = found_idx
                cursor = found_idx + 1
            else:
                missing.append(label)

    claimed: set[int] = set()
    for label, pred, after_label in distinct_steps or []:
        min_idx = 0
        if after_label is not None:
            if after_label not in last_idx_by_label:
                missing.append(label)
                continue
            min_idx = last_idx_by_label[after_label] + 1
        found_idx = -1
        for idx in range(min_idx, len(trace)):
            if idx in claimed:
                continue
            if pred(trace[idx]):
                found_idx = idx
                break
        if found_idx >= 0:
            claimed.add(found_idx)
            matched.append(label)
            last_idx_by_label[label] = found_idx
        else:
            missing.append(label)

    return matched, missing, _compact_observed(trace)
