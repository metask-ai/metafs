import fs from "node:fs";
import path from "node:path";
import {
  detectWorktreeIntercept,
  findGitRoot,
  isMetaFsRepoSync,
  runMetafsJsonSync,
} from "./metafs-lib.mjs";

const SHELL_TOOLS = new Set(["Bash", "shell", "exec_command", "local_shell", "run_command"]);
const FILE_WRITE_TOOLS = new Set(["Edit", "Write", "MultiEdit", "NotebookEdit", "write_file", "edit_file"]);

function readStdin() {
  try {
    return fs.readFileSync(0, "utf8");
  } catch {
    return "";
  }
}

function emit(obj) {
  process.stdout.write(`${JSON.stringify(obj)}\n`);
}

function formatInsideWorkspaceContext() {
  const nodeId = process.env.METAFS_NODE_ID;
  const slot = process.env.METAFS_SLOT || "null";
  const ns = process.env.METAFS_NAMESPACE || "n/a";
  const portBase = process.env.METAFS_PORT_BASE || "";
  const portStride = process.env.METAFS_PORT_STRIDE || "";
  const bindingsFile = process.env.METAFS_BINDINGS_FILE || "";
  let portsSummary = "";
  if (bindingsFile && fs.existsSync(bindingsFile)) {
    try {
      const b = JSON.parse(fs.readFileSync(bindingsFile, "utf8"));
      const entries = b?.ports && typeof b.ports === "object" ? Object.entries(b.ports) : [];
      if (entries.length > 0) {
        portsSummary = ` ports=[${entries.map(([k, v]) => `${k}:${v?.value ?? v}`).join(",")}]`;
      }
    } catch {
      // ignore unreadable bindings file
    }
  }
  const rangeStr =
    portBase && portStride ? ` port_range=${portBase}..${Number(portBase) + Number(portStride) - 1}` : "";
  return [
    `[metafs] Active isolated workspace: node=${nodeId} slot=${slot} ns=${ns}${rangeStr}${portsSummary}`,
    bindingsFile ? `[metafs] Bindings file (0444): ${bindingsFile}` : null,
    "[metafs] Follow skill `metafs-workspace`: never run `git init` in work/, never touch `<repo>/.metafs/` internals, and prefer CLI/env binding overrides over editing tracked files.",
  ]
    .filter(Boolean)
    .join("\n");
}

function handleSessionStart(input) {
  if (process.env.METAFS_NODE_ID) {
    emit({
      hookSpecificOutput: {
        hookEventName: "SessionStart",
        additionalContext: formatInsideWorkspaceContext(),
      },
    });
    return;
  }

  const targetDir = input.cwd || process.cwd();
  const probe = isMetaFsRepoSync(targetDir);
  if (!probe.initialized) {
    emit({});
    return;
  }

  const workspaces = Array.isArray(probe.lsRes?.json?.data?.workspaces)
    ? probe.lsRes.json.data.workspaces
    : [];
  const leasesRes = runMetafsJsonSync(["leases"], probe.gitRoot, 1500);
  const opsRes = runMetafsJsonSync(["ops"], probe.gitRoot, 1500);

  const leases = Array.isArray(leasesRes.json?.data?.leases) ? leasesRes.json.data.leases : [];
  const activeLeases = leases.filter((l) => l.alive_status === "alive" || l.alive_status === "indeterminate");
  const ops = Array.isArray(opsRes.json?.data?.ops) ? opsRes.json.data.ops : [];
  const blockingOps = ops.filter((o) => o.status === "needs_doctor" || o.status === "in_progress" || o.status === "pending");

  const wsSummary =
    workspaces.length === 0
      ? "none"
      : workspaces
          .slice(0, 8)
          .map((w) => `${w.name}(slot=${w.slot ?? "-"},state=${w.state})`)
          .join(", ") + (workspaces.length > 8 ? ` (+${workspaces.length - 8} more)` : "");

  const lines = [
    `[metafs] Repo initialized (${probe.gitRoot}): workspaces=${workspaces.length} [${wsSummary}], active_leases=${activeLeases.length}, blocking_ops=${blockingOps.length}`,
    blockingOps.length > 0
      ? `[metafs] WARNING: ${blockingOps.length} blocking op(s) present; inspect via metafs_overview or run \`metafs sys doctor --repair\`.`
      : null,
    "[metafs] Parallel workspace rule: NEVER use `git worktree add`, `EnterWorktree`, or `Agent(isolation: \"worktree\")`. Use MCP tool `metafs_prepare_worker` (or `metafs create <name> --from host`) and run builds via `metafs exec <ws> --git-shim=readonly -- <cmd>` (see skill `metafs-swarm`).",
  ].filter(Boolean);

  emit({
    hookSpecificOutput: {
      hookEventName: "SessionStart",
      additionalContext: lines.join("\n"),
    },
  });
}

function denyPreToolUse(reason) {
  emit({
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: reason,
    },
  });
}

function extractShellCommand(toolInput) {
  if (!toolInput || typeof toolInput !== "object") return "";
  for (const key of ["command", "cmd", "CommandLine", "script"]) {
    if (typeof toolInput[key] === "string" && toolInput[key].trim()) {
      return toolInput[key];
    }
  }
  return "";
}

function isInsideOrEqual(target, root) {
  const rel = path.relative(root, target);
  return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
}

function handleWorkspacePreToolUse(toolName, toolInput, cwd) {
  const nodeId = process.env.METAFS_NODE_ID || "";
  if (SHELL_TOOLS.has(toolName)) {
    const cmd = extractShellCommand(toolInput);
    if (/(?:^|[;&|(\n])\s*git(?:\s+-C\s+\S+)?\s+init\b/.test(cmd)) {
      denyPreToolUse(
        "MetaFS workspace `work/` intentionally has no `.git` directory; never run `git init` inside a MetaFS workspace."
      );
      return true;
    }
    return false;
  }

  if (FILE_WRITE_TOOLS.has(toolName)) {
    const rawPath = toolInput?.file_path || toolInput?.path || toolInput?.notebook_path || "";
    if (typeof rawPath !== "string" || !rawPath.trim()) return false;
    const abs = path.resolve(cwd || process.cwd(), rawPath.trim());
    const gitRoot = findGitRoot(cwd || process.cwd());
    if (!gitRoot) return false;
    const hostGit = path.join(gitRoot, ".git");
    const hostMetafs = path.join(gitRoot, ".metafs");
    const ownWork = nodeId ? path.join(hostMetafs, "nodes", nodeId, "work") : null;

    if (isInsideOrEqual(abs, hostGit)) {
      denyPreToolUse("MetaFS workspace guardrail: writing directly into host `.git` is blocked.");
      return true;
    }
    if (isInsideOrEqual(abs, hostMetafs) && (!ownWork || !isInsideOrEqual(abs, ownWork))) {
      denyPreToolUse("MetaFS workspace guardrail: writing into `<repo>/.metafs/` internals outside your own `work/` is blocked.");
      return true;
    }
  }
  return false;
}

function handlePreToolUse(input) {
  const toolName = String(input.tool_name || "");
  const toolInput = input.tool_input && typeof input.tool_input === "object" ? input.tool_input : {};
  const cwd = input.cwd || process.cwd();

  if (process.env.METAFS_NODE_ID) {
    if (handleWorkspacePreToolUse(toolName, toolInput, cwd)) return;
    emit({});
    return;
  }

  if (toolName === "EnterWorktree") {
    const probe = isMetaFsRepoSync(cwd);
    if (probe.initialized) {
      denyPreToolUse(
        "MetaFS is initialized in this repository: do not use `EnterWorktree` (cold `git worktree`). Call MCP tool `metafs_prepare_worker` or run `metafs create <name> --from host` instead."
      );
      return;
    }
    emit({});
    return;
  }

  if (toolName === "Agent" && String(toolInput.isolation || "").toLowerCase() === "worktree") {
    const probe = isMetaFsRepoSync(cwd);
    if (probe.initialized) {
      denyPreToolUse(
        "MetaFS is initialized in this repository: do not spawn `Agent` with `isolation: \"worktree\"`. Provision a CoW workspace via `metafs_prepare_worker` (or `metafs create <name> --from host`) and point the subagent at its `work_path`."
      );
      return;
    }
    emit({});
    return;
  }

  if (SHELL_TOOLS.has(toolName)) {
    const cmd = extractShellCommand(toolInput);
    const intercept = detectWorktreeIntercept("run_command", { CommandLine: cmd });
    if (intercept) {
      const probe = isMetaFsRepoSync(cwd);
      if (probe.initialized) {
        denyPreToolUse(intercept.reason);
        return;
      }
    }
  }

  emit({});
}

function main() {
  const raw = readStdin();
  let input = {};
  try {
    input = raw.trim() ? JSON.parse(raw) : {};
  } catch {
    emit({});
    return;
  }

  const modeArg = (process.argv[2] || "").toLowerCase();
  const eventName = String(input.hook_event_name || "");
  if (modeArg === "session-start" || eventName === "SessionStart") {
    handleSessionStart(input);
    return;
  }
  if (modeArg === "pre-tool-use" || eventName === "PreToolUse") {
    handlePreToolUse(input);
    return;
  }
  emit({});
}

try {
  main();
} catch {
  emit({});
}
