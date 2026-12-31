import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  detectWorktreeIntercept,
  findForbiddenWorkspaceShellPathReason,
  findGitInitMatch,
  findGitRoot,
  findHostRepoRootFromWorkspace,
  findOuterMetafsExecHostWriteReason,
  isMetaFsRepoSync,
  lexShellCommand,
  resolveRealPathFollowingDangling,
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

  const workspaces = Array.isArray(probe.lsRes?.json?.data?.workspaces) ? probe.lsRes.json.data.workspaces : [];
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
      : workspaces.slice(0, 8).map((w) => `${w.name}(slot=${w.slot ?? "-"},state=${w.state})`).join(", ") +
        (workspaces.length > 8 ? ` (+${workspaces.length - 8} more)` : "");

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
    if (typeof toolInput[key] === "string" && toolInput[key].trim()) return toolInput[key];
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
    return base === "state.db" || base.startsWith("state.db-") || base === "resources.db" || base.startsWith("resources.db-");
  }
  return false;
}

function isHostWritableMetafsRel(relToMetafs) {
  if (!relToMetafs || relToMetafs.startsWith("..") || path.isAbsolute(relToMetafs)) return false;
  if (relToMetafs === "config.json") return true;
  const parts = relToMetafs.split(path.sep).filter(Boolean);
  return parts.length >= 3 && parts[0] === "nodes" && parts[1] !== "." && parts[1] !== ".." && parts[2] === "work";
}

function inferWorkspaceFromCwd(cwd) {
  if (!cwd) return null;
  const res = resolveRealPathFollowingDangling(path.resolve(cwd));
  if (!res.ok) return null;
  for (let cur = res.real; cur; ) {
    if (path.basename(cur) === "work") {
      const nodeDir = path.dirname(cur);
      const nodeId = path.basename(nodeDir);
      const nodesDir = path.dirname(nodeDir);
      if (nodeId && nodeId !== "." && nodeId !== ".." && path.basename(nodesDir) === "nodes") {
        const metafsDir = path.dirname(nodesDir);
        if (path.basename(metafsDir) === ".metafs") {
          const hostRoot = path.dirname(metafsDir);
          if (fs.existsSync(path.join(metafsDir, "state.db"))) {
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

function extractWriteTargetPaths(toolInput) {
  if (!toolInput || typeof toolInput !== "object") return [];
  const targets = [];
  for (const key of ["file_path", "path", "Path", "TargetFile", "notebook_path", "NotebookPath"]) {
    if (typeof toolInput[key] === "string" && toolInput[key].trim()) targets.push(toolInput[key].trim());
  }
  if (Array.isArray(toolInput.edits)) {
    for (const edit of toolInput.edits) {
      if (edit && typeof edit === "object") {
        for (const key of ["file_path", "path", "Path"]) {
          if (typeof edit[key] === "string" && edit[key].trim()) targets.push(edit[key].trim());
        }
      }
    }
  }
  return [...new Set(targets)];
}

function findLexicalHostRepoRoot(startDir, bindingsFile = process.env.METAFS_BINDINGS_FILE || "") {
  const candidates = [];
  if (typeof bindingsFile === "string" && bindingsFile.trim()) {
    const bfLex = path.resolve(bindingsFile.trim());
    const runtimeDir = path.dirname(path.dirname(bfLex));
    const metafsDir = path.dirname(runtimeDir);
    if (path.basename(runtimeDir) === "runtime" && path.basename(metafsDir) === ".metafs") {
      candidates.push(path.dirname(metafsDir));
    }
  }
  if (startDir) {
    for (let walk = path.resolve(startDir); ; ) {
      if (path.basename(walk) === "work") {
        const nodesDir = path.dirname(path.dirname(walk));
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
  const extraHostRoots = [...new Set([hostRoot, hostReal, ...findLexicalHostRepoRoot(baseDir)].map((p) => path.resolve(p)))];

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

  const extraWorkRoots = [ownWorkLex, ownWorkReal].filter(Boolean);
  if (!envWorkLex && nodeId) {
    for (const h of extraHostRoots) extraWorkRoots.push(path.join(h, ".metafs", "nodes", nodeId, "work"));
  }
  const extraRuntimeRoots = [];
  if (nodeId) {
    for (const h of extraHostRoots) extraRuntimeRoots.push(path.join(h, ".metafs", "runtime", nodeId));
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

function handleWorkspacePreToolUse(toolName, toolInput, cwd, inferredWs = null, preLex = null) {
  const nodeId = process.env.METAFS_NODE_ID || inferredWs?.nodeId || "";
  const baseDir = cwd || process.cwd();
  const wsRoots = resolveWorkspaceGuardRoots(baseDir, nodeId, inferredWs);
  const workDisplay = wsRoots?.ownWorkLex || wsRoots?.ownWorkReal || baseDir;

  if (SHELL_TOOLS.has(toolName)) {
    const cmd = extractShellCommand(toolInput);
    if (!cmd) return false;
    const lex = preLex || lexShellCommand(cmd);
    const metafsHome = path.resolve(process.env.METAFS_HOME || path.join(os.homedir(), ".metafs"));
    const forbiddenInitRoots = wsRoots
      ? [
          wsRoots.hostRoot,
          wsRoots.hostReal,
          wsRoots.hostMetafsLex,
          wsRoots.hostMetafsReal,
          wsRoots.ownWorkLex,
          wsRoots.ownWorkReal,
          ...wsRoots.extraHostRoots,
          ...wsRoots.extraWorkRoots,
          metafsHome,
        ]
      : [baseDir, metafsHome];
    const gitInitMatch = findGitInitMatch(cmd, {
      baseDir,
      workDir: workDisplay,
      forbiddenRoots: forbiddenInitRoots,
      preLex: lex,
    });
    if (gitInitMatch) {
      denyPreToolUse(
        `MetaFS workspace guardrail: blocked \`git init\` (\`${gitInitMatch.slice(0, 80)}\`) inside \`${workDisplay}\` — MetaFS \`work/\` intentionally has no \`.git\` directory; run read-only git commands via \`metafs exec <ws> --no-slot --git-shim=readonly -- git status\` and checkpoint with \`metafs snap <ws> -m "<msg>" --json\`.`
      );
      return true;
    }
    const outerWriteDeny = findOuterMetafsExecHostWriteReason(cmd, baseDir, lex);
    if (outerWriteDeny) {
      denyPreToolUse(outerWriteDeny);
      return true;
    }
    if (wsRoots) {
      const pathDeny = findForbiddenWorkspaceShellPathReason(cmd, {
        hostRoot: wsRoots.hostRoot,
        workRoot: workDisplay,
        initialCwd: baseDir,
        node: nodeId,
        extraHostRoots: wsRoots.extraHostRoots,
        extraWorkRoots: wsRoots.extraWorkRoots,
        extraRuntimeRoots: wsRoots.extraRuntimeRoots,
        preLex: lex,
      });
      if (pathDeny) {
        denyPreToolUse(pathDeny);
        return true;
      }
    }
    return false;
  }

  if (FILE_WRITE_TOOLS.has(toolName)) {
    const rawPaths = extractWriteTargetPaths(toolInput);
    if (rawPaths.length === 0) return false;

    for (const rawPath of rawPaths) {
      const lexicalAbs = path.resolve(baseDir, rawPath);
      const absRes = resolveRealPathFollowingDangling(lexicalAbs);
      if (!absRes.ok) {
        denyPreToolUse(absRes.deny || `MetaFS workspace guardrail: invalid target path \`${rawPath}\` (fail-closed) — write inside \`${workDisplay}/\`.`);
        return true;
      }
      const absReal = absRes.real;

      const inOwnWorkReal = Boolean(wsRoots?.ownWorkReal && isInsideOrEqual(absReal, wsRoots.ownWorkReal));
      const inOwnWorkLex = Boolean(
        wsRoots &&
          ((wsRoots.ownWorkLex && isInsideOrEqual(lexicalAbs, wsRoots.ownWorkLex)) ||
            wsRoots.extraWorkRoots.some((w) => isInsideOrEqual(lexicalAbs, w)))
      );
      if (!(inOwnWorkReal && inOwnWorkLex) && isProtectedHomeDbPath(lexicalAbs, absReal)) {
        denyPreToolUse(
          `MetaFS workspace guardrail: blocked \`${toolName}\` on MetaFS database \`${rawPath}\` — query workspace state via \`metafs status <ws> --json\` instead.`
        );
        return true;
      }
      if (!wsRoots) continue;

      const { hostRoot, hostReal, hostGitLex, hostGitReal, hostMetafsLex, hostMetafsReal, extraHostRoots } = wsRoots;

      if (
        isInsideOrEqual(lexicalAbs, hostGitLex) ||
        isInsideOrEqual(absReal, hostGitReal) ||
        extraHostRoots.some((h) => isInsideOrEqual(lexicalAbs, path.join(h, ".git")))
      ) {
        denyPreToolUse(
          `MetaFS workspace guardrail: blocked \`${toolName}\` on host \`.git\` path \`${rawPath}\` — never modify \`.git\`; checkpoint workspace edits via \`metafs snap <ws> -m "<msg>" --json\`.`
        );
        return true;
      }
      if (inOwnWorkLex && !inOwnWorkReal) {
        denyPreToolUse(
          `MetaFS workspace guardrail: blocked \`${toolName}\` on symlink \`${rawPath}\` (resolves to \`${absReal}\` outside \`${workDisplay}\`) — edit files directly inside \`${workDisplay}/\`.`
        );
        return true;
      }
      const inLexHostMetafs = isInsideOrEqual(lexicalAbs, hostMetafsLex) || extraHostRoots.some((h) => isInsideOrEqual(lexicalAbs, path.join(h, ".metafs")));
      const inAnyHostMetafs = inLexHostMetafs || isInsideOrEqual(absReal, hostMetafsReal);
      const inOwnWork = inOwnWorkReal && (!inLexHostMetafs || inOwnWorkLex);
      if (inAnyHostMetafs && !inOwnWork) {
        denyPreToolUse(
          `MetaFS workspace guardrail: blocked \`${toolName}\` on MetaFS internal path \`${rawPath}\` — edit project files under \`${workDisplay}/\` instead (inspect state via \`metafs status <ws> --json\`).`
        );
        return true;
      }
      const matchedHost = [hostRoot, hostReal, ...extraHostRoots].find((h) => h && isInsideOrEqual(lexicalAbs, h)) || (isInsideOrEqual(absReal, hostReal) ? hostReal : null);
      if (matchedHost && !inOwnWork) {
        const rel = path.relative(matchedHost, isInsideOrEqual(lexicalAbs, matchedHost) ? lexicalAbs : absReal);
        const suggestedPath = path.join(workDisplay, rel);
        denyPreToolUse(
          `MetaFS workspace guardrail: blocked \`${toolName}\` on host path \`${rawPath}\` outside your assigned workspace (${nodeId || "workspace"}) — edit \`${suggestedPath}\` instead.`
        );
        return true;
      }
    }
  }
  return false;
}

function findEnclosingMetafsDir(targetPath) {
  for (let cur = path.resolve(targetPath); ; ) {
    if (path.basename(cur) === ".metafs" && fs.existsSync(path.join(cur, "state.db"))) {
      return cur;
    }
    const parent = path.dirname(cur);
    if (parent === cur) return null;
    cur = parent;
  }
}

function handleHostGuardrailPreToolUse(toolName, toolInput, cwd, gitRoot = null, preLex = null) {
  const hostRoots = [];
  if (gitRoot) {
    hostRoots.push(gitRoot);
    const hostRealRes = resolveRealPathFollowingDangling(gitRoot);
    if (hostRealRes.ok) hostRoots.push(hostRealRes.real);
  }

  if (SHELL_TOOLS.has(toolName)) {
    const cmd = extractShellCommand(toolInput);
    if (!cmd) return false;
    const lex = preLex || lexShellCommand(cmd);
    const gitInitMatch = findGitInitMatch(cmd, { hostOnlyWorkTargets: true, baseDir: cwd || gitRoot || process.cwd(), hostRoots, preLex: lex });
    if (gitInitMatch) {
      denyPreToolUse(
        `MetaFS guardrail: blocked \`git init\` (\`${gitInitMatch.slice(0, 80)}\`) targeting a MetaFS workspace \`work/\` directory — \`work/\` intentionally has no \`.git\`; run commands via \`metafs exec <ws> --git-shim=readonly -- <cmd>\` instead.`
      );
      return true;
    }
    const outerWriteDeny = findOuterMetafsExecHostWriteReason(cmd, cwd || gitRoot || process.cwd(), lex);
    if (outerWriteDeny) {
      denyPreToolUse(outerWriteDeny);
      return true;
    }
    return false;
  }

  if (FILE_WRITE_TOOLS.has(toolName)) {
    const rawPaths = extractWriteTargetPaths(toolInput);
    if (rawPaths.length === 0) return false;
    const baseDir = cwd || process.cwd();

    for (const rawPath of rawPaths) {
      const lexicalAbs = path.resolve(baseDir, rawPath);
      const absRes = resolveRealPathFollowingDangling(lexicalAbs);
      if (!absRes.ok) {
        denyPreToolUse(absRes.deny || `MetaFS guardrail: invalid target path \`${rawPath}\` (fail-closed).`);
        return true;
      }
      const absReal = absRes.real;

      if (isProtectedHomeDbPath(lexicalAbs, absReal)) {
        denyPreToolUse(
          `MetaFS guardrail: blocked \`${toolName}\` on MetaFS database \`${rawPath}\` — never modify \`state.db\`/\`resources.db\` directly; use \`metafs\` CLI subcommands (\`metafs ls\`, \`metafs sys doctor --repair\`).`
        );
        return true;
      }

      const metafsLexDir = findEnclosingMetafsDir(lexicalAbs) || (gitRoot ? path.join(gitRoot, ".metafs") : null);
      const metafsRealDir =
        findEnclosingMetafsDir(absReal) ||
        (hostRoots[1] ? path.join(hostRoots[1], ".metafs") : metafsLexDir ? resolveRealPathFollowingDangling(metafsLexDir).real : null);

      const inLex = Boolean(metafsLexDir && isInsideOrEqual(lexicalAbs, metafsLexDir) && fs.existsSync(path.join(metafsLexDir, "state.db")));
      const inReal = Boolean(metafsRealDir && isInsideOrEqual(absReal, metafsRealDir) && fs.existsSync(path.join(metafsRealDir, "state.db")));
      if (inLex || inReal) {
        const okLex = !inLex || isHostWritableMetafsRel(path.relative(metafsLexDir, lexicalAbs));
        const okReal = !inReal || isHostWritableMetafsRel(path.relative(metafsRealDir, absReal));
        if (!okLex || !okReal) {
          const cfgHint = path.join(metafsLexDir || metafsRealDir, "config.json");
          denyPreToolUse(
            `MetaFS guardrail: blocked \`${toolName}\` on internal control-plane path \`${rawPath}\` — only \`${cfgHint}\` or workspace \`nodes/<id>/work/...\` files may be edited directly; use \`metafs\` CLI subcommands to manage state.`
          );
          return true;
        }
      }
    }
  }
  return false;
}

function isTargetOrCwdMetaFsRepo(cwd, targetDirs = []) {
  if (isMetaFsRepoSync(cwd, { fast: true }).initialized) return true;
  for (const dir of targetDirs) {
    if (dir && isMetaFsRepoSync(path.resolve(cwd, dir), { fast: true }).initialized) return true;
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
        "MetaFS is initialized in this repository: blocked `EnterWorktree` (cold `git worktree`). Call MCP tool `metafs_prepare_worker` or run `metafs create <name> --from host --json` instead."
      );
      return;
    }
    emit({});
    return;
  }

  if ((toolName === "Agent" || toolName === "Task") && String(toolInput.isolation || "").toLowerCase() === "worktree") {
    if (inWorkspaceMode || isMetaFsRepoSync(cwd, { fast: true }).initialized) {
      denyPreToolUse(
        `MetaFS is initialized in this repository: blocked \`${toolName}(isolation: "worktree")\`. Provision a CoW workspace via \`metafs_prepare_worker\` (or \`metafs create <name> --from host --json\`) and point the subagent at its \`work_path\`.`
      );
      return;
    }
    emit({});
    return;
  }

  let shellLex = null;
  if (SHELL_TOOLS.has(toolName)) {
    const cmd = extractShellCommand(toolInput);
    shellLex = cmd ? lexShellCommand(cmd) : null;
    const intercept = detectWorktreeIntercept("run_command", { CommandLine: cmd }, cwd, shellLex);
    if (intercept && (inWorkspaceMode || isTargetOrCwdMetaFsRepo(cwd, intercept.targetDirs))) {
      denyPreToolUse(intercept.reason);
      return;
    }
  }

  if (process.env.METAFS_NODE_ID) {
    if (handleWorkspacePreToolUse(toolName, toolInput, cwd, null, shellLex)) return;
    emit({});
    return;
  }

  if (inferredWs) {
    if (handleWorkspacePreToolUse(toolName, toolInput, cwd, inferredWs, shellLex)) return;
    emit({});
    return;
  }

  if (SHELL_TOOLS.has(toolName) || FILE_WRITE_TOOLS.has(toolName)) {
    const probe = isMetaFsRepoSync(cwd, { fast: true });
    if (handleHostGuardrailPreToolUse(toolName, toolInput, cwd, probe.initialized ? probe.gitRoot : null, shellLex)) return;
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
