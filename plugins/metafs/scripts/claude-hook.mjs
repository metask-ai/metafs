import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  containsForbiddenWorkspaceShellPath,
  detectWorktreeIntercept,
  findGitRoot,
  findHostRepoRootFromWorkspace,
  isMetaFsRepoSync,
  resolveRealPathFollowingDangling,
  runMetafsJsonSync,
  stripQuotedSegments,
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
  const activeLeases = leases.filter((l) => l && (l.alive_status === "alive" || l.alive_status === "indeterminate"));
  const resourceLocks = Array.isArray(leasesRes.json?.data?.resource_locks) ? leasesRes.json.data.resource_locks : [];
  const activeLocks = resourceLocks.filter((l) => l && (l.alive_status === "alive" || l.alive_status === "indeterminate"));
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
    `[metafs] Repo initialized (${probe.gitRoot}): workspaces=${workspaces.length} [${wsSummary}], active_leases=${activeLeases.length}, active_locks=${activeLocks.length}, blocking_ops=${blockingOps.length}`,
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

function handleSubagentStart(input) {
  if (process.env.METAFS_NODE_ID) {
    emit({
      hookSpecificOutput: {
        hookEventName: "SubagentStart",
        additionalContext:
          formatInsideWorkspaceContext() +
          "\n[metafs] You may fork helper child workspaces via `metafs create <child> --from <my-ws>` directly from work/ and remove them before finishing.",
      },
    });
    return;
  }
  const targetDir = input.cwd || process.cwd();
  const inferredWs = inferWorkspaceFromCwd(targetDir);
  if (inferredWs) {
    emit({
      hookSpecificOutput: {
        hookEventName: "SubagentStart",
        additionalContext: [
          `[metafs] Active isolated workspace (inferred from cwd): node=${inferredWs.nodeId} work_path=${inferredWs.ownWorkReal}`,
          "[metafs] Stay strictly inside your assigned `work_path`; never edit the host repo or sibling workspaces, never run `git init` in `work/`, run builds/tests via `metafs exec <ws> --git-shim=readonly -- <cmd>`, and checkpoint via `metafs snap <ws> -m \"<msg>\" --json`.",
          "[metafs] You may fork helper child workspaces via `metafs create <child> --from <my-ws>` directly from work/ and remove them before finishing.",
        ].join("\n"),
      },
    });
    return;
  }
  const probe = isMetaFsRepoSync(targetDir, { fast: true });
  if (!probe.initialized) {
    emit({});
    return;
  }
  emit({
    hookSpecificOutput: {
      hookEventName: "SubagentStart",
      additionalContext: [
        `[metafs] Repo initialized (${probe.gitRoot}): stay strictly inside your assigned \`work_path\` (<repo>/.metafs/nodes/<id>/work); do not edit the host repo or sibling workspaces.`,
        "[metafs] Never run `git init` in `work/` or use `git worktree` / `EnterWorktree`. Run builds/tests via `metafs exec <ws> --git-shim=readonly -- <cmd>` and checkpoint via `metafs snap <ws> -m \"<msg>\" --json`.",
      ].join("\n"),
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

function isProtectedHomeDbPath(lexicalAbs, absReal) {
  const metafsHome = path.resolve(process.env.METAFS_HOME || path.join(os.homedir(), ".metafs"));
  const metafsHomeRes = resolveRealPathFollowingDangling(metafsHome);
  const metafsHomeReal = metafsHomeRes.ok ? metafsHomeRes.real : metafsHome;
  if (isInsideOrEqual(lexicalAbs, metafsHome) || isInsideOrEqual(absReal, metafsHomeReal)) {
    const base = path.basename(absReal);
    return (
      base === "state.db" ||
      base.startsWith("state.db-") ||
      base === "resources.db" ||
      base.startsWith("resources.db-")
    );
  }
  return false;
}

function isInsideAnyWorkspaceWork(relToMetafs) {
  if (!relToMetafs || relToMetafs.startsWith("..") || path.isAbsolute(relToMetafs)) return false;
  const parts = relToMetafs.split(path.sep).filter(Boolean);
  return parts.length >= 3 && parts[0] === "nodes" && parts[1] !== "." && parts[1] !== ".." && parts[2] === "work";
}

function inferWorkspaceFromCwd(cwd) {
  if (!cwd) return null;
  const res = resolveRealPathFollowingDangling(path.resolve(cwd));
  if (!res.ok) return null;
  let cur = res.real;
  while (cur) {
    if (path.basename(cur) === "work") {
      const nodeDir = path.dirname(cur);
      const nodeId = path.basename(nodeDir);
      const nodesDir = path.dirname(nodeDir);
      if (nodeId && nodeId !== "." && nodeId !== ".." && path.basename(nodesDir) === "nodes") {
        const metafsDir = path.dirname(nodesDir);
        if (path.basename(metafsDir) === ".metafs") {
          const hostRoot = path.dirname(metafsDir);
          const dbPath = path.join(metafsDir, "state.db");
          if (fs.existsSync(dbPath)) {
            return {
              hostRoot,
              nodeId,
              ownWorkLex: path.join(hostRoot, ".metafs", "nodes", nodeId, "work"),
              ownWorkReal: cur,
            };
          }
        }
      }
    }
    const parent = path.dirname(cur);
    if (!parent || parent === cur) break;
    cur = parent;
  }
  return null;
}

function extractWriteTargetPath(toolInput) {
  if (!toolInput || typeof toolInput !== "object") return "";
  for (const key of ["file_path", "path", "Path", "notebook_path"]) {
    if (typeof toolInput[key] === "string" && toolInput[key].trim()) {
      return toolInput[key];
    }
  }
  return "";
}

function findLexicalHostRepoRoot(startDir, bindingsFile = process.env.METAFS_BINDINGS_FILE || "") {
  const candidates = [];
  if (typeof bindingsFile === "string" && bindingsFile.trim()) {
    const bfLex = path.resolve(bindingsFile.trim());
    const nodeDir = path.dirname(bfLex);
    const runtimeDir = path.dirname(nodeDir);
    const metafsDir = path.dirname(runtimeDir);
    if (path.basename(runtimeDir) === "runtime" && path.basename(metafsDir) === ".metafs") {
      candidates.push(path.dirname(metafsDir));
    }
  }
  if (startDir) {
    let walk = path.resolve(startDir);
    while (true) {
      if (path.basename(walk) === "work") {
        const nodeDir = path.dirname(walk);
        const nodesDir = path.dirname(nodeDir);
        const metafsDir = path.dirname(nodesDir);
        if (path.basename(nodesDir) === "nodes" && path.basename(metafsDir) === ".metafs") {
          candidates.push(path.dirname(metafsDir));
          break;
        }
      }
      const parent = path.dirname(walk);
      if (parent === walk) break;
      walk = parent;
    }
    const gitLex = findGitRoot(startDir);
    if (gitLex) candidates.push(gitLex);
  }
  return [...new Set(candidates)];
}

function resolveWorkspaceGuardRoots(baseDir, nodeId, inferredWs = null) {
  const hostRoot = inferredWs?.hostRoot || findHostRepoRootFromWorkspace(baseDir);
  if (!hostRoot) return null;
  const hostRealRes = resolveRealPathFollowingDangling(hostRoot);
  const hostReal = hostRealRes.ok ? hostRealRes.real : path.resolve(hostRoot);
  const lexicalHosts = findLexicalHostRepoRoot(baseDir);
  const extraHostRoots = [...new Set([hostRoot, hostReal, ...lexicalHosts].map((p) => path.resolve(p)))];

  const hostGitLex = path.join(hostRoot, ".git");
  const hostGitReal = path.join(hostReal, ".git");
  const hostMetafsLex = path.join(hostRoot, ".metafs");
  const hostMetafsReal = path.join(hostReal, ".metafs");
  const envWorkDir = process.env.METAFS_NODE_ID && process.env.METAFS_WORK_DIR ? process.env.METAFS_WORK_DIR.trim() : "";
  const envWorkLex = envWorkDir ? path.resolve(envWorkDir) : null;
  const envWorkRealRes = envWorkLex ? resolveRealPathFollowingDangling(envWorkLex) : null;
  const envWorkReal = envWorkRealRes && envWorkRealRes.ok ? envWorkRealRes.real : envWorkLex;
  const ownWorkLex = envWorkLex || inferredWs?.ownWorkLex || (nodeId ? path.join(hostMetafsLex, "nodes", nodeId, "work") : null);
  const ownWorkReal = envWorkReal || inferredWs?.ownWorkReal || (nodeId ? path.join(hostMetafsReal, "nodes", nodeId, "work") : null);

  const extraWorkRoots = [];
  if (ownWorkLex) extraWorkRoots.push(ownWorkLex);
  if (ownWorkReal) extraWorkRoots.push(ownWorkReal);
  if (!envWorkLex && nodeId) {
    for (const h of extraHostRoots) {
      extraWorkRoots.push(path.join(h, ".metafs", "nodes", nodeId, "work"));
    }
  }
  const extraRuntimeRoots = [];
  if (nodeId) {
    for (const h of extraHostRoots) {
      extraRuntimeRoots.push(path.join(h, ".metafs", "runtime", nodeId));
    }
  }
  if (process.env.METAFS_BINDINGS_FILE && process.env.METAFS_BINDINGS_FILE.trim()) {
    const bfDir = path.dirname(path.resolve(process.env.METAFS_BINDINGS_FILE.trim()));
    extraRuntimeRoots.push(bfDir);
    const bfRealRes = resolveRealPathFollowingDangling(bfDir);
    if (bfRealRes.ok) extraRuntimeRoots.push(bfRealRes.real);
  }

  return {
    hostRoot,
    hostReal,
    hostGitLex,
    hostGitReal,
    hostMetafsLex,
    hostMetafsReal,
    ownWorkLex,
    ownWorkReal,
    extraHostRoots,
    extraWorkRoots: [...new Set(extraWorkRoots)],
    extraRuntimeRoots: [...new Set(extraRuntimeRoots)],
  };
}

function handleWorkspacePreToolUse(toolName, toolInput, cwd, inferredWs = null) {
  const nodeId = process.env.METAFS_NODE_ID || inferredWs?.nodeId || "";
  const baseDir = cwd || process.cwd();
  if (SHELL_TOOLS.has(toolName)) {
    const cmd = extractShellCommand(toolInput);
    if (!cmd) return false;
    const strippedCmd = stripQuotedSegments(cmd);
    if (/(?:^|[;&|(\r\n])\s*(?:(?:env|command)\s+(?:-[A-Za-z0-9]+\s+|[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*)?(?:\/[^\s;&|]*\/)?git(?:\s+(?:-C\s+\S+|--git-dir(?:=|\s+)\S+|--work-tree(?:=|\s+)\S+|-c\s+\S+))*\s+init\b/.test(strippedCmd)) {
      denyPreToolUse(
        "MetaFS workspace `work/` intentionally has no `.git` directory; never run `git init` inside a MetaFS workspace."
      );
      return true;
    }
    const wsRoots = resolveWorkspaceGuardRoots(baseDir, nodeId, inferredWs);
    if (
      wsRoots &&
      containsForbiddenWorkspaceShellPath(cmd, {
        hostRoot: wsRoots.hostRoot,
        workRoot: wsRoots.ownWorkLex || wsRoots.ownWorkReal || "",
        initialCwd: baseDir,
        node: nodeId,
        extraHostRoots: wsRoots.extraHostRoots,
        extraWorkRoots: wsRoots.extraWorkRoots,
        extraRuntimeRoots: wsRoots.extraRuntimeRoots,
      })
    ) {
      denyPreToolUse(
        `MetaFS workspace guardrail: shell command references host repository or protected MetaFS control-plane path outside your own \`work/\` (${nodeId || "workspace"}).`
      );
      return true;
    }
    return false;
  }

  if (FILE_WRITE_TOOLS.has(toolName)) {
    const rawPath = extractWriteTargetPath(toolInput);
    if (!rawPath) return false;
    const lexicalAbs = path.resolve(baseDir, rawPath.trim());
    const absRes = resolveRealPathFollowingDangling(lexicalAbs);
    if (!absRes.ok) {
      denyPreToolUse(absRes.deny || "MetaFS workspace guardrail: invalid target path (fail-closed).");
      return true;
    }
    const absReal = absRes.real;

    if (isProtectedHomeDbPath(lexicalAbs, absReal)) {
      denyPreToolUse("MetaFS workspace guardrail: writing directly into MetaFS state/resources DB is blocked.");
      return true;
    }

    const wsRoots = resolveWorkspaceGuardRoots(baseDir, nodeId, inferredWs);
    if (!wsRoots) return false;
    const {
      hostRoot,
      hostReal,
      hostGitLex,
      hostGitReal,
      hostMetafsLex,
      hostMetafsReal,
      ownWorkLex,
      ownWorkReal,
      extraHostRoots,
      extraWorkRoots,
    } = wsRoots;

    if (
      isInsideOrEqual(lexicalAbs, hostGitLex) ||
      isInsideOrEqual(absReal, hostGitReal) ||
      extraHostRoots.some((h) => isInsideOrEqual(lexicalAbs, path.join(h, ".git")))
    ) {
      denyPreToolUse("MetaFS workspace guardrail: writing directly into host `.git` is blocked.");
      return true;
    }
    const inLexHostMetafs =
      isInsideOrEqual(lexicalAbs, hostMetafsLex) ||
      extraHostRoots.some((h) => isInsideOrEqual(lexicalAbs, path.join(h, ".metafs")));
    const inAnyHostMetafs = inLexHostMetafs || isInsideOrEqual(absReal, hostMetafsReal);
    const inOwnWorkReal = Boolean(ownWorkReal && isInsideOrEqual(absReal, ownWorkReal));
    const inOwnWorkLex = Boolean(
      (ownWorkLex && isInsideOrEqual(lexicalAbs, ownWorkLex)) ||
        extraWorkRoots.some((w) => isInsideOrEqual(lexicalAbs, w))
    );
    const inOwnWork = inOwnWorkReal && (!inLexHostMetafs || inOwnWorkLex);
    if (inAnyHostMetafs && !inOwnWork) {
      denyPreToolUse("MetaFS workspace guardrail: writing into `<repo>/.metafs/` internals outside your own `work/` is blocked.");
      return true;
    }
    const inHostRepo =
      isInsideOrEqual(lexicalAbs, hostRoot) ||
      isInsideOrEqual(absReal, hostReal) ||
      extraHostRoots.some((h) => isInsideOrEqual(lexicalAbs, h));
    if (inHostRepo && !inOwnWork) {
      denyPreToolUse(
        `MetaFS workspace guardrail: writing to host repository outside your own \`work/\` (${nodeId || "workspace"}) is blocked.`
      );
      return true;
    }
  }
  return false;
}

function handleHostGuardrailPreToolUse(toolName, toolInput, cwd, gitRoot) {
  if (SHELL_TOOLS.has(toolName)) {
    const cmd = extractShellCommand(toolInput);
    const targetsWorkGitInit =
      /(?:^|[;&|(\n])\s*git\s+-C\s+["']?[^\s"']*\.metafs\/nodes\/[^/\s"']+\/work(?:\/[^\s"']*)?["']?\s+init\b/.test(cmd) ||
      /(?:^|[;&|(\n])\s*(?:cd|pushd)\s+["']?[^\s"']*\.metafs\/nodes\/[^/\s"']+\/work(?:\/[^\s"']*)?["']?\s*(?:&&|;)\s*git(?:\s+-C\s+\S+)?\s+init\b/.test(
        cmd
      );
    if (targetsWorkGitInit) {
      denyPreToolUse(
        "MetaFS workspace `work/` intentionally has no `.git` directory; never run `git init` inside a MetaFS workspace."
      );
      return true;
    }
    return false;
  }

  if (FILE_WRITE_TOOLS.has(toolName)) {
    const rawPath = extractWriteTargetPath(toolInput);
    if (!rawPath) return false;
    const baseDir = cwd || process.cwd();
    const lexicalAbs = path.resolve(baseDir, rawPath.trim());
    const absRes = resolveRealPathFollowingDangling(lexicalAbs);
    if (!absRes.ok) {
      denyPreToolUse(absRes.deny || "MetaFS guardrail: invalid target path (fail-closed).");
      return true;
    }
    const absReal = absRes.real;

    if (isProtectedHomeDbPath(lexicalAbs, absReal)) {
      denyPreToolUse("MetaFS guardrail: writing directly into MetaFS state/resources DB is blocked.");
      return true;
    }

    const hostRealRes = resolveRealPathFollowingDangling(gitRoot);
    const hostReal = hostRealRes.ok ? hostRealRes.real : path.resolve(gitRoot);
    const hostMetafsLex = path.join(gitRoot, ".metafs");
    const hostMetafsReal = path.join(hostReal, ".metafs");
    const inLex = isInsideOrEqual(lexicalAbs, hostMetafsLex);
    const inReal = isInsideOrEqual(absReal, hostMetafsReal);
    if (inLex || inReal) {
      const okLex = !inLex || isInsideAnyWorkspaceWork(path.relative(hostMetafsLex, lexicalAbs));
      const okReal = !inReal || isInsideAnyWorkspaceWork(path.relative(hostMetafsReal, absReal));
      if (!okLex || !okReal) {
        denyPreToolUse("MetaFS guardrail: writing into `<repo>/.metafs/` internals outside `nodes/<id>/work/` is blocked.");
        return true;
      }
    }
  }
  return false;
}

function handlePreToolUse(input) {
  const toolName = String(input.tool_name || "");
  const toolInput = input.tool_input && typeof input.tool_input === "object" ? input.tool_input : {};
  const cwd = input.cwd || process.cwd();
  const inferredWs = process.env.METAFS_NODE_ID ? null : inferWorkspaceFromCwd(cwd);
  const inWorkspaceMode = Boolean(process.env.METAFS_NODE_ID || inferredWs);

  if (toolName === "EnterWorktree") {
    if (inWorkspaceMode || isMetaFsRepoSync(cwd, { fast: true }).initialized) {
      denyPreToolUse(
        "MetaFS is initialized in this repository: do not use `EnterWorktree` (cold `git worktree`). Call MCP tool `metafs_prepare_worker` or run `metafs create <name> --from host` instead."
      );
      return;
    }
    emit({});
    return;
  }

  if (toolName === "Agent" && String(toolInput.isolation || "").toLowerCase() === "worktree") {
    if (inWorkspaceMode || isMetaFsRepoSync(cwd, { fast: true }).initialized) {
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
    if (intercept && (inWorkspaceMode || isMetaFsRepoSync(cwd, { fast: true }).initialized)) {
      denyPreToolUse(intercept.reason);
      return;
    }
  }

  if (process.env.METAFS_NODE_ID) {
    if (handleWorkspacePreToolUse(toolName, toolInput, cwd)) return;
    emit({});
    return;
  }

  if (inferredWs) {
    if (handleWorkspacePreToolUse(toolName, toolInput, cwd, inferredWs)) return;
    emit({});
    return;
  }

  if (SHELL_TOOLS.has(toolName) || FILE_WRITE_TOOLS.has(toolName)) {
    const probe = isMetaFsRepoSync(cwd, { fast: true });
    if (probe.initialized && probe.gitRoot) {
      if (handleHostGuardrailPreToolUse(toolName, toolInput, cwd, probe.gitRoot)) return;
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
  if (modeArg === "subagent-start" || eventName === "SubagentStart") {
    handleSubagentStart(input);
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
