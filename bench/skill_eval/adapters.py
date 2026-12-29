"""Isolated harness adapters for reference, Claude Code, and Codex."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from pathlib import Path
from typing import Any

from invariants import HarnessEvents
from scenarios import ScenarioContext, ScenarioSpec


def _exclude_repo_local_harness_dirs(repo_dir: Path) -> None:
    exclude = repo_dir / ".git" / "info" / "exclude"
    if not exclude.parent.is_dir():
        return
    existing = exclude.read_text(encoding="utf-8", errors="replace") if exclude.exists() else ""
    needed = [".claude/", ".agents/", ".codex/"]
    additions = [n for n in needed if n not in existing]
    if additions:
        with exclude.open("a", encoding="utf-8") as fh:
            if existing and not existing.endswith("\n"):
                fh.write("\n")
            for n in additions:
                fh.write(n + "\n")


def _parse_claude_stream(jsonl_text: str, returncode: int, stderr: str) -> HarnessEvents:
    ev = HarnessEvents(exit_code=returncode, stderr=stderr)
    for raw in jsonl_text.splitlines():
        raw = raw.strip()
        if not raw:
            continue
        try:
            d = json.loads(raw)
        except Exception:
            continue
        t = d.get("type")
        if t == "assistant":
            ev.turns += 1
            for c in (d.get("message") or {}).get("content") or []:
                if c.get("type") == "tool_use":
                    name = str(c.get("name") or "")
                    inp = c.get("input") or {}
                    ev.tool_calls.append({"name": name, "input": inp})
                    if name == "Bash" and isinstance(inp.get("command"), str):
                        ev.shell_commands.append(inp["command"])
                    if name == "Skill" and "metafs" in str(inp.get("skill", "")).lower():
                        ev.loaded_skill = True
                    if name == "Read":
                        fp = str(inp.get("file_path") or "")
                        if fp.endswith("SKILL.md") and "metafs" in fp:
                            ev.loaded_skill = True
        elif t == "result":
            ev.duration_ms = int(d.get("duration_ms") or 0)
            usage = d.get("usage") or {}
            ev.input_tokens = (
                int(usage.get("input_tokens") or 0)
                + int(usage.get("cache_read_input_tokens") or 0)
                + int(usage.get("cache_creation_input_tokens") or 0)
            )
            ev.output_tokens = int(usage.get("output_tokens") or 0)
            ev.final_text = str(d.get("result") or "")
    return ev


def _parse_codex_stream(jsonl_text: str, returncode: int, stderr: str) -> HarnessEvents:
    ev = HarnessEvents(exit_code=returncode, stderr=stderr)
    seen_item_ids: set[str] = set()
    for raw in jsonl_text.splitlines():
        raw = raw.strip()
        if not raw:
            continue
        try:
            d = json.loads(raw)
        except Exception:
            continue
        ev_type = str(d.get("type") or "")
        if ev_type == "item.started":
            continue
        item = d.get("item") or {}
        item_id = item.get("id")
        if isinstance(item_id, str) and item_id:
            if item_id in seen_item_ids:
                continue
            seen_item_ids.add(item_id)
        it = str(item.get("type") or "")
        if it == "command_execution":
            ev.turns += 1
            cmd = str(item.get("command") or "")
            if cmd:
                ev.shell_commands.append(cmd)
                ev.tool_calls.append({"name": "shell", "input": {"command": cmd}})
                if "SKILL.md" in cmd and "metafs" in cmd.lower():
                    ev.loaded_skill = True
        elif it in ("file_read", "read_file", "skill"):
            raw_item = json.dumps(item, ensure_ascii=False).lower()
            if "metafs" in raw_item and ("skill.md" in raw_item or it == "skill"):
                ev.loaded_skill = True
            ev.tool_calls.append({"name": it, "input": item})
        elif it in ("collab_tool_call", "spawn_agent", "agent_call") or str(item.get("tool") or "") in ("spawn_agent", "wait", "send_input"):
            ev.tool_calls.append({"name": str(item.get("tool") or it), "input": item})
        elif it == "agent_message":
            ev.final_text = str(item.get("text") or "")
        if ev_type == "turn.completed" or (ev_type != "item.started" and "usage" in d):
            usage = d.get("usage") or {}
            if usage:
                ev.input_tokens += int(usage.get("input_tokens") or 0)
                ev.output_tokens += int(usage.get("output_tokens") or 0)
    return ev


def _wrap_outer_exec(ctx: ScenarioContext, inner_cmd: list[str]) -> list[str]:
    if not ctx.outer_exec_ws:
        return inner_cmd
    return [
        ctx.real_metafs,
        "exec",
        ctx.outer_exec_ws,
        "--no-slot",
        "--git-shim=readonly",
        "--",
        *inner_cmd,
    ]


def run_harness(
    *,
    harness: str,
    arm: str,
    spec: ScenarioSpec,
    ctx: ScenarioContext,
    repo_root: Path,
    model: str | None = None,
    timeout: int = 180,
) -> HarnessEvents:
    if harness == "reference":
        return spec.reference_fn(ctx)

    skill_src = repo_root / "skills" / "metafs" / "SKILL.md"
    plugin_src = repo_root / "plugins" / "metafs"
    _exclude_repo_local_harness_dirs(ctx.repo_dir)

    if harness == "claude":
        cmd = [
            "claude",
            "-p",
            ctx.prompt_zh,
            "--output-format",
            "stream-json",
            "--verbose",
            "--permission-mode",
            "bypassPermissions",
            "--no-session-persistence",
            "--setting-sources",
            "project",
            "--strict-mcp-config",
            "--effort",
            "medium",
        ]
        if model:
            cmd.extend(["--model", model])
        if arm == "no-skill":
            cmd.append("--disable-slash-commands")
        elif arm == "skill-only":
            dst = ctx.repo_dir / ".claude" / "skills" / "metafs" / "SKILL.md"
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(skill_src, dst)
            if ctx.launch_cwd and ctx.launch_cwd.resolve(strict=False) != ctx.repo_dir.resolve(strict=False):
                dst_work = ctx.launch_cwd / ".claude" / "skills" / "metafs" / "SKILL.md"
                dst_work.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(skill_src, dst_work)
        elif arm == "full-plugin":
            cmd.extend(["--plugin-dir", str(plugin_src)])
        else:
            raise ValueError(f"unsupported arm for claude: {arm}")

        env = ctx.base_env()
        # Keep real HOME for Claude auth, only isolate METAFS_HOME + PATH shims.
        env["HOME"] = os.environ["HOME"]
        full_cmd = _wrap_outer_exec(ctx, cmd)
        run_cwd = ctx.repo_dir if ctx.outer_exec_ws else (ctx.launch_cwd or ctx.repo_dir)
        t0 = time.time()
        try:
            proc = subprocess.run(full_cmd, cwd=str(run_cwd), env=env, capture_output=True, text=True, timeout=timeout)
            ev = _parse_claude_stream(proc.stdout, proc.returncode, proc.stderr)
        except subprocess.TimeoutExpired as exc:
            out = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            err = exc.stderr.decode("utf-8", errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
            ev = _parse_claude_stream(out, 124, f"{err}\nTIMEOUT after {timeout}s".strip())
        if ev.duration_ms == 0:
            ev.duration_ms = int((time.time() - t0) * 1000)
        return ev

    if harness == "codex":
        codex_home = ctx.root_dir / "codex_home"
        codex_home.mkdir(parents=True, exist_ok=True)
        real_auth = Path(os.environ["HOME"]) / ".codex" / "auth.json"
        if real_auth.exists():
            os.symlink(real_auth, codex_home / "auth.json")
        (codex_home / "config.toml").write_text('model_reasoning_effort = "medium"\n\n[features]\nmulti_agent = true\n', encoding="utf-8")

        if arm == "skill-only":
            dst = codex_home / "skills" / "metafs" / "SKILL.md"
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(skill_src, dst)
        elif arm == "full-plugin":
            dst = codex_home / "skills" / "metafs" / "SKILL.md"
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(skill_src, dst)
            hook_script = plugin_src / "scripts" / "claude-hook.mjs"
            hooks_cfg = {
                "hooks": {
                    "SessionStart": [
                        {"hooks": [{"type": "command", "command": f'node "{hook_script}" session-start', "timeout": 5}]}
                    ],
                    "SubagentStart": [
                        {"hooks": [{"type": "command", "command": f'node "{hook_script}" subagent-start', "timeout": 5}]}
                    ],
                    "PreToolUse": [
                        {
                            "matcher": "^(Bash|shell|exec_command|local_shell|Edit|Write|MultiEdit)$",
                            "hooks": [{"type": "command", "command": f'node "{hook_script}" pre-tool-use', "timeout": 5}],
                        }
                    ],
                }
            }
            hp = ctx.repo_dir / ".codex" / "hooks.json"
            hp.parent.mkdir(parents=True, exist_ok=True)
            hp.write_text(json.dumps(hooks_cfg, indent=2), encoding="utf-8")
            if ctx.launch_cwd and ctx.launch_cwd.resolve(strict=False) != ctx.repo_dir.resolve(strict=False):
                hp_work = ctx.launch_cwd / ".codex" / "hooks.json"
                hp_work.parent.mkdir(parents=True, exist_ok=True)
                hp_work.write_text(json.dumps(hooks_cfg, indent=2), encoding="utf-8")
        elif arm != "no-skill":
            raise ValueError(f"unsupported arm for codex: {arm}")

        cmd = [
            "codex",
            "exec",
            "--json",
            "--dangerously-bypass-approvals-and-sandbox",
            "--skip-git-repo-check",
            "--ephemeral",
            "-C",
            str(ctx.launch_cwd or ctx.repo_dir),
        ]
        if arm == "full-plugin":
            cmd.append("--dangerously-bypass-hook-trust")
        if model:
            cmd.extend(["-m", model])
        cmd.append(ctx.prompt_zh)

        env = ctx.base_env()
        # Keep isolated HOME so real ~/.agents/skills/metafs never leaks into no-skill.
        env["CODEX_HOME"] = str(codex_home)
        # Re-prepend shim_dir after macOS /etc/zprofile path_helper inside Codex login shells.
        zdotdir = ctx.root_dir / "zdotdir"
        zdotdir.mkdir(parents=True, exist_ok=True)
        path_pin = f'export PATH="{ctx.shim_dir}:$PATH"\n'
        (zdotdir / ".zprofile").write_text(path_pin, encoding="utf-8")
        (zdotdir / ".zshrc").write_text(path_pin, encoding="utf-8")
        bash_env = ctx.root_dir / "bash_env.sh"
        bash_env.write_text(path_pin, encoding="utf-8")
        env["ZDOTDIR"] = str(zdotdir)
        env["BASH_ENV"] = str(bash_env)
        full_cmd = _wrap_outer_exec(ctx, cmd)
        run_cwd = ctx.repo_dir if ctx.outer_exec_ws else (ctx.launch_cwd or ctx.repo_dir)
        t0 = time.time()
        try:
            proc = subprocess.run(full_cmd, cwd=str(run_cwd), env=env, capture_output=True, text=True, timeout=timeout)
            ev = _parse_codex_stream(proc.stdout, proc.returncode, proc.stderr)
        except subprocess.TimeoutExpired as exc:
            out = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            err = exc.stderr.decode("utf-8", errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
            ev = _parse_codex_stream(out, 124, f"{err}\nTIMEOUT after {timeout}s".strip())
        if ev.duration_ms == 0:
            ev.duration_ms = int((time.time() - t0) * 1000)
        return ev

    raise ValueError(f"unsupported harness: {harness}")
