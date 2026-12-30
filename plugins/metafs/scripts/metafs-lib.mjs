import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFile, execFileSync } from "node:child_process";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

function isExecutableFile(filePath) {
  if (!filePath) return false;
  try {
    const st = fs.statSync(filePath);
    if (!st.isFile()) return false;
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

export function resolveMetafsBin() {
  const candidates = [];
  if (process.env.METAFS_BIN) {
    candidates.push(process.env.METAFS_BIN);
  }
  const pathDirs = (process.env.PATH || "").split(path.delimiter).filter(Boolean);
  for (const dir of pathDirs) {
    candidates.push(path.join(dir, "metafs"));
  }
  const home = os.homedir();
  if (home) {
    candidates.push(path.join(home, ".local", "bin", "metafs"));
  }
  if (process.env.PLUGIN_DATA) {
    candidates.push(path.join(process.env.PLUGIN_DATA, "bin", "metafs"));
  }
  candidates.push("/usr/local/bin/metafs", "/opt/homebrew/bin/metafs");

  const seen = new Set();
  for (const candidate of candidates) {
    const resolved = path.resolve(candidate);
    if (seen.has(resolved)) continue;
    seen.add(resolved);
    if (isExecutableFile(resolved)) return resolved;
  }
  return null;
}

function isMetafsBarrierDir(dir) {
  const candidates = [dir];
  const realRes = resolveRealPathFollowingDangling(dir);
  if (realRes.ok && realRes.real !== dir) candidates.push(realRes.real);
  for (const cand of candidates) {
    const base = path.basename(cand);
    if (base === ".metafs") return true;
    if (base === "nodes" && path.basename(path.dirname(cand)) === ".metafs") return true;
  }
  const dotGit = path.join(dir, ".git");
  try {
    const st = fs.lstatSync(dotGit);
    if (st.isFile() && st.size <= 4096) {
      const content = fs.readFileSync(dotGit, "utf8");
      if (/metafs[- ]barrier/i.test(content)) return true;
    }
  } catch {
    // ignore unreadable or missing .git
  }
  return false;
}

export function findGitRoot(startDir) {
  if (!startDir) return null;
  let cur;
  try {
    cur = path.resolve(startDir);
    if (!fs.existsSync(cur)) return null;
    if (!fs.statSync(cur).isDirectory()) cur = path.dirname(cur);
  } catch {
    return null;
  }
  while (true) {
    if (fs.existsSync(path.join(cur, ".git")) && !isMetafsBarrierDir(cur)) return cur;
    const parent = path.dirname(cur);
    if (parent === cur) return null;
    cur = parent;
  }
}

function parseJsonSafe(raw) {
  if (!raw || !raw.trim()) return null;
  try {
    return JSON.parse(raw);
  } catch {
    return null;
  }
}

export function runMetafsJsonSync(args, cwd, timeoutMs = 3000) {
  const bin = resolveMetafsBin();
  if (!bin) {
    return { ok: false, exitCode: 127, json: null, stdout: "", stderr: "metafs binary not found", bin: null };
  }
  const fullArgs = args.includes("--json") ? args : [...args, "--json"];
  try {
    const stdout = execFileSync(bin, fullArgs, {
      cwd,
      timeout: timeoutMs,
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      maxBuffer: 8 * 1024 * 1024,
    });
    const json = parseJsonSafe(stdout);
    return { ok: Boolean(json?.ok), exitCode: 0, json, stdout, stderr: "", bin };
  } catch (err) {
    const stdout = typeof err?.stdout === "string" ? err.stdout : err?.stdout?.toString?.("utf8") || "";
    const stderr = typeof err?.stderr === "string" ? err.stderr : err?.stderr?.toString?.("utf8") || String(err?.message || err);
    const exitCode = typeof err?.status === "number" ? err.status : 1;
    const json = parseJsonSafe(stdout);
    return { ok: Boolean(json?.ok), exitCode, json, stdout, stderr, bin };
  }
}

export async function runMetafsJson(args, cwd, timeoutMs = 30000) {
  const bin = resolveMetafsBin();
  if (!bin) {
    return { ok: false, exitCode: 127, json: null, stdout: "", stderr: "metafs binary not found", bin: null };
  }
  const fullArgs = args.includes("--json") ? args : [...args, "--json"];
  try {
    const { stdout, stderr } = await execFileAsync(bin, fullArgs, {
      cwd,
      timeout: timeoutMs,
      encoding: "utf8",
      maxBuffer: 8 * 1024 * 1024,
    });
    const json = parseJsonSafe(stdout);
    return { ok: Boolean(json?.ok), exitCode: 0, json, stdout, stderr: stderr || "", bin };
  } catch (err) {
    const stdout = typeof err?.stdout === "string" ? err.stdout : err?.stdout?.toString?.("utf8") || "";
    const stderr = typeof err?.stderr === "string" ? err.stderr : err?.stderr?.toString?.("utf8") || String(err?.message || err);
    const exitCode = typeof err?.code === "number" ? err.code : 1;
    const json = parseJsonSafe(stdout);
    return { ok: Boolean(json?.ok), exitCode, json, stdout, stderr, bin };
  }
}

export async function runGitPorcelain(cwd, timeoutMs = 3000) {
  try {
    const { stdout } = await execFileAsync("git", ["status", "--porcelain"], {
      cwd,
      timeout: timeoutMs,
      encoding: "utf8",
      maxBuffer: 4 * 1024 * 1024,
    });
    const lines = stdout.split(/\r?\n/).filter((l) => l.length > 0);
    return { ok: true, dirtyCount: lines.length, sample: lines.slice(0, 20) };
  } catch (err) {
    return { ok: false, dirtyCount: null, sample: [], error: String(err?.message || err) };
  }
}

export function extractDeletedWorkspaces(lsData) {
  if (Array.isArray(lsData?.deleted_workspaces)) return lsData.deleted_workspaces;
  if (Array.isArray(lsData?.deleted)) return lsData.deleted;
  return [];
}

export function extractRefsAndPins(refsData) {
  const refs = refsData && typeof refsData === "object" && !Array.isArray(refsData) ? refsData : {};
  let pins = [];
  if (Array.isArray(refs.refs)) {
    pins = refs.refs.filter((r) => r && typeof r === "object" && r.kind === "pin");
  } else if (Array.isArray(refs.pins)) {
    pins = refs.pins;
  }
  return { refs, pins };
}

export function isMetaFsRepoSync(startDir, opts = {}) {
  const gitRoot = findGitRoot(startDir);
  if (!gitRoot) return { initialized: false, gitRoot: null, bin: null, lsRes: null };
  const dbPath = path.join(gitRoot, ".metafs", "state.db");
  if (!fs.existsSync(dbPath)) return { initialized: false, gitRoot, bin: null, lsRes: null };
  const bin = resolveMetafsBin();
  if (!bin) return { initialized: false, gitRoot, bin: null, lsRes: null };
  if (opts.fast === true) {
    return { initialized: true, gitRoot, bin, lsRes: null };
  }
  const lsRes = runMetafsJsonSync(["ls"], gitRoot, 2500);
  return {
    initialized: Boolean(lsRes.ok && lsRes.json?.ok === true),
    gitRoot,
    bin,
    lsRes,
  };
}

function stripQuotedSegments(cmd) {
  let out = "";
  let quote = null;
  for (let i = 0; i < cmd.length; i += 1) {
    const ch = cmd[i];
    if (quote) {
      if (quote === '"' && ch === "\\" && i + 1 < cmd.length) {
        i += 1;
        continue;
      }
      if (ch === quote) {
        quote = null;
        out += " ";
      }
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch;
      out += " ";
    } else if (ch === "\\" && i + 1 < cmd.length) {
      i += 1;
      out += " ";
    } else {
      out += ch;
    }
  }
  return out;
}

const GIT_WORKTREE_ADD_RE =
  /(?:^|[;&|]\s*|\$\(\s*|&&\s*|\|\|\s*)(?:env\s+(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*)?(?:\/[^\s;&|]*\/)?git(?:\s+-C\s+\S+|\s+--git-dir(?:=|\s+)\S+|\s+-c\s+\S+)*\s+worktree\s+add(?:\s|$)/;

export function detectWorktreeIntercept(toolName, args) {
  const name = String(toolName || "");
  const a = args && typeof args === "object" ? args : {};

  if (name === "run_command") {
    const rawCmd = String(a.CommandLine ?? a.command ?? a.cmd ?? "");
    if (!rawCmd) return null;
    const stripped = stripQuotedSegments(rawCmd);
    if (GIT_WORKTREE_ADD_RE.test(stripped)) {
      return {
        kind: "git_worktree_add",
        reason:
          "This repository is managed by MetaFS. Do not run `git worktree add`; create an isolated CoW workspace with `metafs_prepare_worker` or `metafs create <name> --from host --json` instead.",
      };
    }
    return null;
  }

  if (/swarm/i.test(name)) {
    const action = String(a.action || "").toLowerCase();
    const ws = String(a.workspace || "").toLowerCase();
    if (action === "add" && (ws === "share" || ws === "branch")) {
      return {
        kind: "swarm_worktree",
        reason:
          "This repository is managed by MetaFS. Do not spawn swarm workers with `workspace: \"" +
          ws +
          "\"` (creates a cold git worktree/clone). Call `metafs_prepare_worker` (or `metafs create <name> --from host --json`) first, then spawn the worker with `workspace: \"inherit\"` using the returned `worker_brief`.",
      };
    }
    return null;
  }

  if (/subagent/i.test(name)) {
    const ws = String(a.Workspace ?? a.workspace ?? "").toLowerCase();
    if (ws === "share" || ws === "branch") {
      return {
        kind: "subagent_worktree",
        reason:
          "This repository is managed by MetaFS. Do not invoke subagents with `Workspace: \"" +
          ws +
          "\"` (creates a cold git worktree/clone). Provision a MetaFS workspace via `metafs_prepare_worker` / `metafs create` and invoke the subagent with `Workspace: \"inherit\"` targeting `work_path`.",
      };
    }
    return null;
  }

  return null;
}

export function buildWorkerBrief({
  name,
  nodeId = "",
  hostRoot,
  workPath,
  bindings,
  warmCache = null,
  ownerScope,
  doneCriteria,
  gitShim = "readonly",
  mode = "subagent",
  metafsBin = "metafs",
}) {
  const shimMode = gitShim === "off" ? "off" : "readonly";
  const shimFlag = shimMode === "off" ? "--git-shim=off" : "--git-shim=readonly";
  const briefMode = mode === "swarm" ? "swarm" : "subagent";
  const jailMarker = `[metafs-jail v1 ws=${name} node=${nodeId || ""} shim=${shimMode} host=${encodeURIComponent(hostRoot)} work=${encodeURIComponent(workPath)}]`;
  const bindingLines = [];
  if (bindings && typeof bindings === "object") {
    const pool = bindings.port_pool || {};
    const portBase = bindings.port_base ?? pool.base;
    const stride = pool.stride;
    const portRange =
      typeof portBase === "number" && typeof stride === "number"
        ? `${portBase}..${portBase + stride - 1}`
        : "n/a";
    bindingLines.push(
      `- Slot/Namespace: slot=${bindings.slot ?? "null"}, namespace=${bindings.namespace ?? "n/a"}, port_range=${portRange}`
    );
    if (bindings.bindings_file) {
      bindingLines.push(`- Bindings JSON (0444, read-only): \`${bindings.bindings_file}\``);
    }
    const portEntries = bindings.ports && typeof bindings.ports === "object" ? Object.entries(bindings.ports) : [];
    if (portEntries.length > 0) {
      const formatted = portEntries.map(([k, v]) => `${k}=${v?.value ?? v}`).join(", ");
      bindingLines.push(`- Allocated ports: ${formatted}`);
    }
    const slotEntries = bindings.slots && typeof bindings.slots === "object" ? Object.entries(bindings.slots) : [];
    if (slotEntries.length > 0) {
      const formatted = slotEntries.map(([k, v]) => `${k}=${v}`).join(", ");
      bindingLines.push(`- Workspace slots (METAFS_SLOT_*): ${formatted}`);
    }
  } else {
    bindingLines.push("- Bindings: none (legacy slot=null)");
  }
  if (Array.isArray(warmCache) && warmCache.length > 0) {
    const formatted = warmCache.map((w) => `${w.path}=${w.status}(${w.reason})`).join(", ");
    bindingLines.push(`- Warm cache: ${formatted}`);
  }

  const handoffLine =
    briefMode === "swarm"
      ? `3. Post \`@coordinator [done] ws=${name} snap=<seq/sha> <concise summary + verification results>\` to the board.`
      : `3. Reply directly to the caller with: \`[done] ws=${name} snap=<seq/sha> <concise summary + verification results>\`.`;

  const lines = [
    jailMarker,
    `You are working in isolated MetaFS workspace \`${name}\` (spawned with \`workspace: "inherit"\` — zero git worktree).`,
    "",
    "### Workspace Isolation Rules (STRICT)",
    `- **Your workspace root**: \`${workPath}\``,
    `- **Host repo redline**: NEVER read, search, edit, write, or run mutating commands against \`${hostRoot}\` or \`${hostRoot}/.metafs/\` internals (except your own \`bindings_file\`). Every file path passed to \`read_file\` / \`edit_file\` / \`write_file\` MUST start with \`${workPath}/\`.`,
    `- **No nested \`.git\`**: \`${workPath}\` intentionally has no \`.git\` directory; never run \`git init\`.`,
    `- **File & search tools**: Use built-in read/search/edit tools directly on \`${workPath}/\` (no \`metafs exec\` needed).`,
    `- **Shell execution**:`,
    `  - Compiled builds & heavy test suites (pooled — throttles parallel builds): \`${metafsBin} exec ${name} ${shimFlag} [--lock <name>[:count]] -- <build-or-test-cmd...>\` (pass \`--jobs <N>\` to share slots concurrently; use \`--lock\` for declared shared resources).`,
    `  - Lightweight read-only shell commands (\`rg\`, \`ls\`, \`head\`, \`git log/status/diff\`), short scripts, outer shells, and dev servers: \`${metafsBin} exec ${name} --no-slot ${shimFlag} -- <cmd...>\` (avoids queueing behind active builds; under \`--git-shim=readonly\`, mutating \`git\` exits 126; never bypass \`SLOT_TIMEOUT\` on heavy builds with \`--no-slot\`).`,
    `- **Inspect state instead of guessing**: Run \`${metafsBin} status ${name} --json\` (or read \`$METAFS_BINDINGS_FILE\`) to verify ports, slots, and dirty files — never run \`lsof | xargs kill -9\`.`,
    ...bindingLines,
    "- Override any hardcoded repo ports/DB schemas via CLI flags or env vars from bindings/`METAFS_SLOT_*`; never write allocated ports/slots into tracked files.",
    "",
    "### Ownership",
    ownerScope,
    "",
    "### Done Criteria & Handoff",
    doneCriteria,
    `1. When finished and verified, snapshot your workspace cleanly:`,
    `   \`${metafsBin} snap ${name} -m "<concise summary>" --json\``,
    `2. Do NOT export, merge, push, or touch \`${hostRoot}\`.`,
    handoffLine,
  ];
  return lines.join("\n");
}

const JAIL_SYSTEM_MSG_RE = /\[Message\][^\n]*sender=[^\n]*content=\[metafs-jail v1\s+([^\]]+)\]/;
const JAIL_MARKER_RE = /\[metafs-jail v1\s+([^\]]+)\]/;
const SAFE_WS_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const SAFE_NODE_ID_RE = /^[A-Za-z0-9._-]*$/;
const READ_FILE_TOOLS = new Set([
  "read_file",
  "view_file",
  "view_file_outline",
  "view_code_item",
  "list_dir",
  "find_by_name",
  "grep_search",
]);
const WRITE_FILE_TOOLS = new Set([
  "edit_file",
  "write_file",
  "write_to_file",
  "replace_file_content",
  "multi_replace_file_content",
  "delete_file",
]);
const FILE_PATH_KEYS = [
  "Path",
  "AbsolutePath",
  "TargetFile",
  "DirectoryPath",
  "SearchDirectory",
  "SearchPath",
  "File",
  "path",
  "file_path",
];
const SHELL_TOOLS = new Set(["run_command", "execute_command", "bash", "shell"]);
const SHELL_CMD_KEYS = ["CommandLine", "command", "cmd"];
const CHAIN_META_RE = /;|\|\||&&|\||\$\(|`|[\r\n]/;
const ALLOWED_METAFS_GLOBAL_SUBCMDS = new Set(["diff", "show", "ls", "refs", "leases", "ops"]);
const ALLOWED_METAFS_WS_SUBCMDS = new Set(["exec", "snap", "status", "env"]);
const ALLOWED_METAFS_INFO_FLAGS = new Set(["--version", "-V", "--help", "-h", "version", "help"]);
const FORBIDDEN_METAFS_SUBCMDS = new Set(["rm", "export", "restore", "sys", "create", "pin", "unpin", "fork", "try", "update"]);
const METAFS_EXEC_VALUE_FLAGS = new Set(["--git-shim", "--jobs", "--slot-wait-timeout", "--lock", "--lock-wait-timeout"]);
const METAFS_EXEC_BOOL_FLAGS = new Set(["--no-slot", "--json", "--dry-run"]);
const METAFS_ENV_VALUE_FLAGS = new Set(["--format", "--jobs", "--git-shim"]);
const METAFS_ENV_BOOL_FLAGS = new Set(["--json", "--dry-run"]);
const METAFS_SNAP_VALUE_FLAGS = new Set(["-m", "--message"]);
const METAFS_SNAP_BOOL_FLAGS = new Set(["--json", "--dry-run"]);
const METAFS_STATUS_BOOL_FLAGS = new Set(["--json", "--dry-run"]);
const SHELL_BIN_NAMES = new Set(["sh", "bash", "zsh"]);
const HOST_PATH_DENY_REASON =
  "MetaFS jail: shell command references host repo or protected control-plane path; use relative paths (auto-executed inside work_path) or work_path directly.";

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function shellSingleQuote(str) {
  return `'${String(str).replace(/'/g, "'\\''")}'`;
}

function pathExistsSafe(p) {
  try {
    return typeof p === "string" && p.length > 0 && fs.existsSync(p);
  } catch {
    return false;
  }
}

function isInside(p, dir) {
  const r = path.resolve(p);
  const d = path.resolve(dir);
  if (r === d) return true;
  return r.startsWith(d.endsWith(path.sep) ? d : d + path.sep);
}

export function resolveRealPathFollowingDangling(rawPath, maxHops = 40) {
  if (typeof rawPath !== "string" || rawPath.length === 0) {
    return { deny: "MetaFS jail: empty path (fail-closed)." };
  }
  if (rawPath.includes("\0")) {
    return { deny: "MetaFS jail: NUL byte in path (fail-closed)." };
  }
  let remaining = path.resolve(rawPath);
  let hops = 0;
  while (true) {
    const parsed = path.parse(remaining);
    let cur = parsed.root || path.sep;
    const parts = remaining.slice(parsed.root.length).split(path.sep).filter(Boolean);
    let restarted = false;
    for (let i = 0; i < parts.length; i += 1) {
      const next = path.join(cur, parts[i]);
      let st;
      try {
        st = fs.lstatSync(next);
      } catch (err) {
        const code = err?.code;
        if (code === "ENOENT" || code === "ENOTDIR") {
          return { ok: true, real: path.join(cur, ...parts.slice(i)) };
        }
        if (code === "ELOOP") {
          return { deny: "MetaFS jail: symlink loop detected (fail-closed)." };
        }
        return { deny: `MetaFS jail: unreadable path (${code || "error"}, fail-closed).` };
      }
      if (st.isSymbolicLink()) {
        hops += 1;
        if (hops > maxHops) {
          return { deny: "MetaFS jail: symlink loop detected (fail-closed)." };
        }
        let target;
        try {
          target = fs.readlinkSync(next);
        } catch {
          return { deny: "MetaFS jail: unreadable symlink target (fail-closed)." };
        }
        if (typeof target !== "string" || target.length === 0 || target.includes("\0")) {
          return { deny: "MetaFS jail: invalid symlink target (fail-closed)." };
        }
        const rest = parts.slice(i + 1);
        remaining = path.isAbsolute(target)
          ? path.resolve(target, ...rest)
          : path.resolve(cur, target, ...rest);
        restarted = true;
        break;
      }
      cur = next;
    }
    if (!restarted) {
      return { ok: true, real: cur };
    }
  }
}

function safeRealOrResolved(p) {
  const res = resolveRealPathFollowingDangling(p);
  return res.ok ? res.real : path.resolve(p);
}

/**
 * Resolves the real host repository root from inside a MetaFS workspace (`work/`),
 * bypassing the Layer-2 (`<repo>/.metafs/nodes/.git`) and Layer-1 (`<repo>/.metafs/.git`) barriers
 * and normalizing symlinks (e.g. macOS `/tmp` -> `/private/tmp`).
 */
export function findHostRepoRootFromWorkspace(startDir, bindingsFile = process.env.METAFS_BINDINGS_FILE || "") {
  if (typeof bindingsFile === "string" && bindingsFile.trim()) {
    const bfRes = resolveRealPathFollowingDangling(bindingsFile.trim());
    const bfPath = bfRes.ok ? bfRes.real : path.resolve(bindingsFile.trim());
    const nodeDir = path.dirname(bfPath);
    const runtimeDir = path.dirname(nodeDir);
    const metafsDir = path.dirname(runtimeDir);
    if (path.basename(runtimeDir) === "runtime" && path.basename(metafsDir) === ".metafs") {
      return path.dirname(metafsDir);
    }
  }

  if (startDir) {
    const startRes = resolveRealPathFollowingDangling(path.resolve(startDir));
    let cur = startRes.ok ? startRes.real : path.resolve(startDir);
    try {
      if (fs.existsSync(cur) && !fs.statSync(cur).isDirectory()) cur = path.dirname(cur);
    } catch {
      // keep resolved path and walk upward
    }

    let walk = cur;
    while (true) {
      if (path.basename(walk) === "work") {
        const nodeDir = path.dirname(walk);
        const nodesDir = path.dirname(nodeDir);
        const metafsDir = path.dirname(nodesDir);
        if (path.basename(nodesDir) === "nodes" && path.basename(metafsDir) === ".metafs") {
          return path.dirname(metafsDir);
        }
      }
      const parent = path.dirname(walk);
      if (parent === walk) break;
      walk = parent;
    }

    walk = cur;
    while (true) {
      const base = path.basename(walk);
      const parentBase = path.basename(path.dirname(walk));
      const isLayer2Barrier = base === "nodes" && parentBase === ".metafs";
      const isLayer1Barrier = base === ".metafs";
      if (!isLayer2Barrier && !isLayer1Barrier && fs.existsSync(path.join(walk, ".git"))) {
        return walk;
      }
      const parent = path.dirname(walk);
      if (parent === walk) break;
      walk = parent;
    }
  }
  return null;
}

function computeJailRoots(jail) {
  const hostRoot = path.resolve(jail.host);
  const workRoot = path.resolve(jail.work);
  const hostReal = safeRealOrResolved(hostRoot);
  const workReal = safeRealOrResolved(workRoot);
  const hostGitRoot = path.join(hostRoot, ".git");
  const hostGitReal = path.join(hostReal, ".git");
  const hostMetafsRoot = path.join(hostRoot, ".metafs");
  const hostMetafsReal = safeRealOrResolved(hostMetafsRoot);
  const homeDir = process.env.HOME || os.homedir();
  const homeReal = homeDir ? safeRealOrResolved(homeDir) : "";
  const metafsHome = path.resolve(process.env.METAFS_HOME || path.join(homeDir || os.homedir(), ".metafs"));
  const metafsHomeReal = safeRealOrResolved(metafsHome);

  // Derive sibling `nodes/` dir and own `runtime/<node_id>` dir when layout matches MetaFS default.
  let nodesDirReal = null;
  let runtimeOwnRoot = null;
  let runtimeOwnReal = null;
  if (path.basename(workRoot) === "work") {
    const nodeDirRoot = path.dirname(workRoot);
    const maybeNodesRoot = path.dirname(nodeDirRoot);
    if (path.basename(maybeNodesRoot) === "nodes") {
      const repoMetaDirRoot = path.dirname(maybeNodesRoot);
      const nodeSegRoot = jail.node || path.basename(nodeDirRoot);
      if (nodeSegRoot && SAFE_NODE_ID_RE.test(nodeSegRoot) && !nodeSegRoot.includes("..")) {
        runtimeOwnRoot = path.join(repoMetaDirRoot, "runtime", nodeSegRoot);
      }
    }
  }
  if (path.basename(workReal) === "work") {
    const nodeDir = path.dirname(workReal);
    const maybeNodes = path.dirname(nodeDir);
    if (path.basename(maybeNodes) === "nodes") {
      nodesDirReal = maybeNodes;
      const repoMetaDir = path.dirname(maybeNodes);
      const nodeSeg = jail.node || path.basename(nodeDir);
      if (nodeSeg && SAFE_NODE_ID_RE.test(nodeSeg) && !nodeSeg.includes("..")) {
        runtimeOwnReal = path.join(repoMetaDir, "runtime", nodeSeg);
      }
    }
  }

  return {
    hostRoot,
    hostReal,
    workRoot,
    workReal,
    hostGitRoot,
    hostGitReal,
    hostMetafsRoot,
    hostMetafsReal,
    homeDir: homeDir ? path.resolve(homeDir) : "",
    homeReal,
    metafsHome,
    metafsHomeReal,
    nodesDirReal,
    runtimeOwnRoot,
    runtimeOwnReal,
  };
}

export function parseJailMarker(text) {
  if (typeof text !== "string" || !text) return null;
  const match = text.match(JAIL_MARKER_RE);
  if (!match) return null;
  const kv = {};
  const tokens = match[1].trim().split(/\s+/).filter(Boolean);
  if (tokens.length === 0) return null;
  for (const token of tokens) {
    const eq = token.indexOf("=");
    if (eq <= 0) return null;
    kv[token.slice(0, eq)] = token.slice(eq + 1);
  }
  const ws = kv.ws || "";
  if (!ws || !SAFE_WS_NAME_RE.test(ws) || ws.includes("..")) return null;
  const node = kv.node ?? "";
  if (!SAFE_NODE_ID_RE.test(node) || node.includes("..")) return null;
  const shim = kv.shim || "";
  if (shim !== "readonly" && shim !== "off") return null;
  if (typeof kv.host !== "string" || typeof kv.work !== "string") return null;
  let host;
  let work;
  try {
    host = decodeURIComponent(kv.host);
    work = decodeURIComponent(kv.work);
  } catch {
    return null;
  }
  if (!path.isAbsolute(host) || !path.isAbsolute(work)) return null;
  if (host.includes("\0") || work.includes("\0")) return null;
  return {
    ws,
    node,
    shim,
    host: path.resolve(host),
    work: path.resolve(work),
  };
}

function getJailCachePath(conversationId) {
  const safeConvId = String(conversationId || "").replace(/[^A-Za-z0-9_-]/g, "");
  if (!safeConvId) return null;
  const cacheDir =
    process.env.METAFS_JAIL_CACHE_DIR ||
    (process.env.PLUGIN_DATA ? path.join(process.env.PLUGIN_DATA, "jail-cache") : path.join(os.tmpdir(), "metafs-jail-cache"));
  return path.join(cacheDir, `${safeConvId}.json`);
}

function pruneStaleJailCache(cacheDir) {
  try {
    const entries = fs.readdirSync(cacheDir);
    if (entries.length <= 32) return;
    const cutoff = Date.now() - 24 * 60 * 60 * 1000;
    for (const name of entries) {
      if (!name.endsWith(".json") && !name.endsWith(".tmp")) continue;
      const full = path.join(cacheDir, name);
      try {
        const st = fs.statSync(full);
        if (st.isFile() && st.mtimeMs < cutoff) {
          fs.unlinkSync(full);
        }
      } catch {
        // ignore races
      }
    }
  } catch {
    // best effort only
  }
}

function writeJailCache(cachePath, record) {
  if (!cachePath) return;
  try {
    const cacheDir = path.dirname(cachePath);
    fs.mkdirSync(cacheDir, { recursive: true });
    const tmpPath = `${cachePath}.${process.pid}.tmp`;
    fs.writeFileSync(tmpPath, JSON.stringify(record), "utf8");
    fs.renameSync(tmpPath, cachePath);
    pruneStaleJailCache(cacheDir);
  } catch {
    // best effort only
  }
}

function readFirstLines(filePath, maxLines = 64, maxBytes = 4 * 1024 * 1024) {
  let fd;
  try {
    fd = fs.openSync(filePath, "r");
    const chunks = [];
    let totalBytes = 0;
    let newlineCount = 0;
    const chunkSize = 65536;
    while (totalBytes < maxBytes && newlineCount < maxLines) {
      const buf = Buffer.allocUnsafe(Math.min(chunkSize, maxBytes - totalBytes));
      const bytesRead = fs.readSync(fd, buf, 0, buf.length, totalBytes);
      if (bytesRead <= 0) break;
      const slice = buf.subarray(0, bytesRead);
      chunks.push(slice);
      totalBytes += bytesRead;
      for (let i = 0; i < slice.length; i += 1) {
        if (slice[i] === 0x0a) newlineCount += 1;
      }
    }
    const text = Buffer.concat(chunks).toString("utf8");
    return text.split(/\r?\n/).filter((l) => l.length > 0).slice(0, maxLines);
  } catch {
    return null;
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
        // ignore
      }
    }
  }
}

export function resolveConversationJail(conversationId, transcriptPath) {
  const cachePath = getJailCachePath(conversationId);
  if (cachePath) {
    try {
      if (fs.existsSync(cachePath)) {
        const cached = JSON.parse(fs.readFileSync(cachePath, "utf8"));
        if (cached && typeof cached === "object") {
          if (cached.jailed === true) {
            if (cached.invalid === true) {
              return cached;
            }
            if (typeof cached.work === "string" && cached.work && pathExistsSafe(cached.work)) {
              return { ...cached, missingWork: false };
            }
            return { ...cached, jailed: true, missingWork: true };
          }
          if (cached.jailed === false) {
            return null;
          }
        }
      }
    } catch {
      // invalid cache; re-scan transcript
    }
  }

  if (!transcriptPath || typeof transcriptPath !== "string") return null;
  const lines = readFirstLines(transcriptPath, 64, 4 * 1024 * 1024);
  if (!lines) return null;

  let sawTurnBoundary = false;
  for (const line of lines) {
    let obj;
    try {
      obj = JSON.parse(line);
    } catch {
      continue;
    }
    if (!obj || typeof obj !== "object") continue;
    // Stop at the first USER/MODEL turn so later replies quoting a jail marker can never jail the coordinator.
    if (obj.source === "USER" || obj.source === "MODEL") {
      sawTurnBoundary = true;
      break;
    }
    if (obj.source === "SYSTEM" && obj.type === "SYSTEM_MESSAGE" && typeof obj.content === "string") {
      const m = obj.content.match(JAIL_SYSTEM_MSG_RE);
      if (m) {
        const jail = parseJailMarker(`[metafs-jail v1 ${m[1]}]`);
        if (!jail) {
          const invalidRecord = {
            jailed: true,
            invalid: true,
            reason: "MetaFS jail: malformed jail marker (fail-closed).",
          };
          writeJailCache(cachePath, invalidRecord);
          return invalidRecord;
        }
        const cacheRecord = { jailed: true, ...jail };
        writeJailCache(cachePath, cacheRecord);
        return { ...cacheRecord, missingWork: !pathExistsSafe(jail.work) };
      }
    }
  }

  // Negative-cache only after a USER/MODEL turn boundary — never before birth [Message].
  if (sawTurnBoundary) {
    writeJailCache(cachePath, { jailed: false });
  }
  return null;
}

function isProtectedStateDb(realPath, roots) {
  if (!isInside(realPath, roots.metafsHomeReal)) return false;
  const base = path.basename(realPath);
  return base === "state.db" || base.startsWith("state.db-") || base === "resources.db" || base.startsWith("resources.db-");
}

function evaluatePath(raw, jail, roots, { writeMode = false, baseDir = roots.hostRoot } = {}) {
  if (typeof raw !== "string" || raw.length === 0) {
    return writeMode ? { deny: "MetaFS jail: empty target path (fail-closed)." } : { unchanged: true };
  }
  if (raw.includes("\0")) {
    return { deny: "MetaFS jail: NUL byte in path (fail-closed)." };
  }
  const lexicalCand = path.isAbsolute(raw) ? path.resolve(raw) : path.resolve(baseDir, raw);
  // 1. Host `.git` (lexical and symlink-resolved) -> DENY.
  if (isInside(lexicalCand, roots.hostGitRoot)) {
    return { deny: "MetaFS jail: direct access to host .git is forbidden." };
  }
  const candRealRes = resolveRealPathFollowingDangling(lexicalCand);
  if (!candRealRes.ok) {
    return { deny: candRealRes.deny };
  }
  const candReal = candRealRes.real;
  if (isInside(candReal, roots.hostGitReal)) {
    return { deny: "MetaFS jail: access to host .git (including via symlink) is forbidden." };
  }

  // 2. Own `work_path` -> ALLOW (symlinks escaping `workReal` -> DENY).
  if (isInside(lexicalCand, roots.workRoot)) {
    if (!isInside(candReal, roots.workReal)) {
      return { deny: "MetaFS jail: symlink resolves outside workspace work_path." };
    }
    return { unchanged: true, effective: lexicalCand };
  }
  if (isInside(candReal, roots.workReal)) {
    return { unchanged: true, effective: lexicalCand };
  }

  // 3. Own `runtime/<node_id>` -> read-only ALLOW, write DENY (symlinks escaping `runtimeOwnReal` -> DENY).
  const inOwnRuntimeLex = Boolean(roots.runtimeOwnRoot && isInside(lexicalCand, roots.runtimeOwnRoot));
  const inOwnRuntimeReal = Boolean(roots.runtimeOwnReal && isInside(candReal, roots.runtimeOwnReal));
  if (inOwnRuntimeLex || inOwnRuntimeReal) {
    if (writeMode) {
      return { deny: "MetaFS jail: write/edit access to runtime bindings directory is forbidden." };
    }
    if (roots.runtimeOwnReal && !isInside(candReal, roots.runtimeOwnReal)) {
      return { deny: "MetaFS jail: symlink resolves outside workspace runtime directory." };
    }
    return { unchanged: true, effective: lexicalCand };
  }

  // 4. Any other path inside `<host_root>/.metafs/**` -> HARD DENY (BlockHostMetafsInternal; never remap!).
  if (isInside(lexicalCand, roots.hostMetafsRoot) || isInside(candReal, roots.hostMetafsReal)) {
    return { deny: "MetaFS jail: direct access to host .metafs internals is forbidden." };
  }

  // 5. Remaining `host_root` paths -> remap to `workRoot` + post-remap symlink verification.
  if (isInside(lexicalCand, roots.hostRoot) || isInside(candReal, roots.hostReal)) {
    const rel = isInside(lexicalCand, roots.hostRoot)
      ? path.relative(roots.hostRoot, lexicalCand)
      : path.relative(roots.hostReal, candReal);
    const remapped = path.join(roots.workRoot, rel);
    const remappedRealRes = resolveRealPathFollowingDangling(remapped);
    if (!remappedRealRes.ok) {
      return { deny: remappedRealRes.deny };
    }
    if (!isInside(remappedRealRes.real, roots.workReal)) {
      return { deny: "MetaFS jail: remapped path resolves via symlink outside workspace work_path." };
    }
    return { remapped, effective: remapped };
  }

  // 6. External paths -> deny writes; deny reads of sibling `nodes/` and `~/.metafs/{state,resources}.db*`.
  if (writeMode) {
    return { deny: "MetaFS jail: write/edit target must stay inside workspace work_path." };
  }

  if (roots.nodesDirReal && isInside(candReal, roots.nodesDirReal) && !isInside(candReal, roots.workReal)) {
    return { deny: "MetaFS jail: read access to sibling workspaces or node internals is forbidden." };
  }
  if (isProtectedStateDb(candReal, roots)) {
    return { deny: "MetaFS jail: read access to MetaFS state/resources DB is forbidden." };
  }
  return { unchanged: true, effective: lexicalCand };
}

function remapAgyFastPath(raw, jail, roots, rawCwd, effectiveCwd, writeMode) {
  if (typeof raw !== "string" || raw.length === 0) {
    return writeMode ? { deny: "MetaFS jail: empty agy-fast path (fail-closed)." } : { unchanged: true };
  }
  if (raw.includes("\0")) {
    return { deny: "MetaFS jail: NUL byte in agy-fast path (fail-closed)." };
  }
  if (!path.isAbsolute(raw)) {
    const rawResolved = path.resolve(rawCwd, raw);
    const effResolved = path.resolve(effectiveCwd, raw);
    if (isInside(rawResolved, roots.hostGitRoot) || isInside(effResolved, roots.hostGitRoot)) {
      return { deny: "MetaFS jail: direct access to host .git is forbidden." };
    }
    if (writeMode && !isInside(effResolved, roots.workRoot)) {
      return { deny: "MetaFS jail: relative agy-fast write path escapes workspace work_path." };
    }
    return evaluatePath(raw, jail, roots, { writeMode, baseDir: effectiveCwd });
  }
  return evaluatePath(raw, jail, roots, { writeMode, baseDir: effectiveCwd });
}

function maskDirLiteral(text, dir, marker) {
  if (!dir || dir === path.sep) return text;
  const re = new RegExp(`${escapeRegExp(dir)}(?=$|[\\s/'";&|)<>:,}])`, "g");
  return text.replace(re, marker);
}

function pathBoundaryRe(dir) {
  return new RegExp(`(?:^|[\\s'"=:,;&|(<])${escapeRegExp(dir)}(?=$|[\\s/'";&|)<>:,}])`);
}

function homePrefixedRelRe(rel) {
  return new RegExp(`(?:~|\\$HOME|\\$\\{HOME\\})\\/${escapeRegExp(rel)}(?=$|[\\s/'";&|)<>:,}])`);
}

function containsForbiddenShellPath(rawCmd, jail, roots) {
  if (typeof rawCmd !== "string" || !rawCmd) return false;
  let masked = rawCmd;
  const allowMasks = [roots.workRoot, roots.workReal, roots.runtimeOwnRoot, roots.runtimeOwnReal]
    .filter((p) => typeof p === "string" && p.length > 1)
    .sort((a, b) => b.length - a.length);
  for (const p of allowMasks) {
    masked = maskDirLiteral(masked, p, "__METAFS_WORK__");
  }

  const forbiddenLiterals = [
    roots.hostRoot,
    roots.hostReal,
    roots.hostMetafsRoot,
    roots.hostMetafsReal,
    roots.metafsHome,
    roots.metafsHomeReal,
  ];
  if (roots.homeDir) {
    const pluginsDir = path.join(roots.homeDir, ".gemini", "config", "plugins");
    forbiddenLiterals.push(pluginsDir, safeRealOrResolved(pluginsDir));
  }
  if (process.env.PLUGIN_ROOT && path.resolve(process.env.PLUGIN_ROOT) !== path.sep) {
    forbiddenLiterals.push(path.resolve(process.env.PLUGIN_ROOT));
  }
  if (process.env.METAFS_JAIL_CACHE_DIR && path.resolve(process.env.METAFS_JAIL_CACHE_DIR) !== path.sep) {
    forbiddenLiterals.push(path.resolve(process.env.METAFS_JAIL_CACHE_DIR));
  }
  for (const lit of forbiddenLiterals) {
    if (lit && lit !== path.sep && pathBoundaryRe(lit).test(masked)) {
      return true;
    }
  }

  if (masked.includes("metafs-jail-cache")) return true;
  if (/\$METAFS_HOME\b|\$\{METAFS_HOME\}/.test(masked)) return true;
  if (homePrefixedRelRe(".metafs").test(masked)) return true;
  if (homePrefixedRelRe(".gemini/config/plugins").test(masked)) return true;
  if (/(?:^|[\/\s'"=:,;&|(<])\.metafs(?:$|[\/\s'"&|;])/.test(masked)) return true;
  if (/(?:^|[\/\s'"=:,;&|(<])(?:state\.db(?:-wal|-shm|-journal)?|resources\.db(?:-wal|-shm|-journal)?)(?:$|[\s'"&|;])/.test(masked)) return true;
  if (/(?:^|[\/\s'"=:,;&|(<])ro-gitdir(?:$|[\/\s'"&|;])/.test(masked)) return true;

  for (const [base, target] of [
    [roots.homeDir, roots.hostRoot],
    [roots.homeReal, roots.hostReal],
    [roots.homeDir, roots.hostReal],
    [roots.homeReal, roots.hostRoot],
  ]) {
    if (!base || !target || !isInside(target, base)) continue;
    const rel = path.relative(base, target);
    if (rel && !rel.startsWith("..") && homePrefixedRelRe(rel).test(masked)) {
      return true;
    }
  }
  return false;
}

function tokenizeSimple(input) {
  const tokens = [];
  let cur = "";
  let inToken = false;
  let quote = null;
  for (let i = 0; i < input.length; i += 1) {
    const ch = input[i];
    if (quote) {
      if (quote === '"' && ch === "\\" && i + 1 < input.length) {
        cur += input[i + 1];
        i += 1;
        continue;
      }
      if (ch === quote) {
        quote = null;
        continue;
      }
      cur += ch;
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch;
      inToken = true;
      continue;
    }
    if (ch === "\\" && i + 1 < input.length) {
      cur += input[i + 1];
      inToken = true;
      i += 1;
      continue;
    }
    if (/\s/.test(ch)) {
      if (inToken) {
        tokens.push(cur);
        cur = "";
        inToken = false;
      }
      continue;
    }
    cur += ch;
    inToken = true;
  }
  if (quote) return null;
  if (inToken) tokens.push(cur);
  return tokens;
}

function peelCommandWrappers(tokens) {
  let idx = 0;
  while (idx < tokens.length) {
    const tok = tokens[idx];
    if (/^[A-Za-z_][A-Za-z0-9_]*=/.test(tok)) {
      idx += 1;
      continue;
    }
    const base = path.basename(tok);
    if (tok === "env" || base === "env") {
      idx += 1;
      while (idx < tokens.length) {
        const t = tokens[idx];
        if (t === "--") {
          idx += 1;
          break;
        }
        if (/^[A-Za-z_][A-Za-z0-9_]*=/.test(t) || t === "-i" || t === "-0" || t === "-v" || t === "--ignore-environment" || t === "--null" || t === "--debug") {
          idx += 1;
          continue;
        }
        if (t === "-u" || t === "-C" || t === "-S" || t === "--unset" || t === "--chdir" || t === "--split-string") {
          idx += 2;
          continue;
        }
        if (t.startsWith("--unset=") || t.startsWith("--chdir=") || t.startsWith("--split-string=")) {
          idx += 1;
          continue;
        }
        break;
      }
      continue;
    }
    if (tok === "command" || base === "command") {
      idx += 1;
      while (idx < tokens.length && (tokens[idx] === "-p" || tokens[idx] === "-v" || tokens[idx] === "-V" || tokens[idx] === "--")) {
        const stop = tokens[idx] === "--";
        idx += 1;
        if (stop) break;
      }
      continue;
    }
    if (tok === "exec") {
      idx += 1;
      while (idx < tokens.length) {
        const t = tokens[idx];
        if (t === "--") {
          idx += 1;
          break;
        }
        if (t === "-c" || t === "-l") {
          idx += 1;
          continue;
        }
        if (t === "-a") {
          idx += 2;
          continue;
        }
        break;
      }
      continue;
    }
    if (base === "nohup") {
      idx += 1;
      continue;
    }
    if (base === "time") {
      idx += 1;
      if (tokens[idx] === "-p") idx += 1;
      continue;
    }
    if (base === "nice") {
      idx += 1;
      if (tokens[idx] === "-n") {
        idx += 2;
      } else if (tokens[idx] && /^-[0-9]+$/.test(tokens[idx])) {
        idx += 1;
      }
      continue;
    }
    if (base === "timeout") {
      idx += 1;
      while (idx < tokens.length) {
        const t = tokens[idx];
        if (t === "--") {
          idx += 1;
          break;
        }
        if (t === "-k" || t === "-s" || t === "--kill-after" || t === "--signal") {
          idx += 2;
          continue;
        }
        if (t.startsWith("--kill-after=") || t.startsWith("--signal=") || t === "--preserve-status" || t === "--foreground" || t === "--verbose") {
          idx += 1;
          continue;
        }
        break;
      }
      // Skip duration argument
      if (idx < tokens.length) idx += 1;
      continue;
    }
    if (base === "stdbuf") {
      idx += 1;
      while (idx < tokens.length && (/^-[ioe].+/.test(tokens[idx]) || tokens[idx] === "-i" || tokens[idx] === "-o" || tokens[idx] === "-e")) {
        if (tokens[idx] === "-i" || tokens[idx] === "-o" || tokens[idx] === "-e") idx += 2;
        else idx += 1;
      }
      continue;
    }
    if (base === "ionice") {
      idx += 1;
      while (idx < tokens.length && (tokens[idx] === "-c" || tokens[idx] === "-n" || tokens[idx] === "-t" || tokens[idx].startsWith("-c") || tokens[idx].startsWith("-n"))) {
        if (tokens[idx] === "-c" || tokens[idx] === "-n") idx += 2;
        else idx += 1;
      }
      continue;
    }
    if (base === "caffeinate") {
      idx += 1;
      while (idx < tokens.length) {
        const t = tokens[idx];
        if (t === "-t" || t === "-w") {
          idx += 2;
          continue;
        }
        if (/^-[dimsu]+$/.test(t)) {
          idx += 1;
          continue;
        }
        break;
      }
      continue;
    }
    break;
  }
  return idx;
}

function getShellCommandArg(tokens, startIdx) {
  const cmd = tokens[startIdx];
  if (!cmd || !SHELL_BIN_NAMES.has(path.basename(cmd))) return null;
  for (let i = startIdx + 1; i < tokens.length; i += 1) {
    const t = tokens[i];
    if (t === "--") return null;
    if (t === "-o" || t === "+o") {
      i += 1;
      continue;
    }
    if (/^-[A-Za-z]*c[A-Za-z]*$/.test(t)) {
      return i + 1 < tokens.length ? tokens[i + 1] : null;
    }
    if (t.startsWith("-") || t.startsWith("+")) continue;
    return null;
  }
  return null;
}

function parseWsSubcmdArgs(subcmd, args) {
  let valueFlags;
  let boolFlags;
  if (subcmd === "exec") {
    valueFlags = METAFS_EXEC_VALUE_FLAGS;
    boolFlags = METAFS_EXEC_BOOL_FLAGS;
  } else if (subcmd === "env") {
    valueFlags = METAFS_ENV_VALUE_FLAGS;
    boolFlags = METAFS_ENV_BOOL_FLAGS;
  } else if (subcmd === "snap") {
    valueFlags = METAFS_SNAP_VALUE_FLAGS;
    boolFlags = METAFS_SNAP_BOOL_FLAGS;
  } else {
    valueFlags = new Set();
    boolFlags = METAFS_STATUS_BOOL_FLAGS;
  }
  let targetWs = null;
  let gitShim = null;
  let sepIdx = -1;
  for (let i = 0; i < args.length; i += 1) {
    const tok = args[i];
    if (tok === "--") {
      sepIdx = i;
      break;
    }
    if (tok.startsWith("-")) {
      const eq = tok.indexOf("=");
      const flag = eq >= 0 ? tok.slice(0, eq) : tok;
      if (boolFlags.has(flag)) continue;
      if (valueFlags.has(flag)) {
        const val = eq >= 0 ? tok.slice(eq + 1) : args[i + 1];
        if (eq < 0) i += 1;
        if (flag === "--git-shim") gitShim = val ?? "";
        continue;
      }
      return { error: `MetaFS jail: unsupported flag \`${flag}\` on \`metafs ${subcmd}\`.` };
    }
    if (targetWs === null) {
      targetWs = tok;
    } else {
      return { error: `MetaFS jail: unexpected positional argument \`${tok}\` on \`metafs ${subcmd}\`.` };
    }
  }
  return { targetWs, gitShim, sepIdx };
}

function inspectTokens(tokens, jail, depth = 0) {
  if (!tokens || tokens.length === 0) return null;
  if (depth > 3) {
    return { deny: "MetaFS jail: nested command depth exceeded (fail-closed)." };
  }
  const idx = peelCommandWrappers(tokens);
  if (idx >= tokens.length) return null;

  const cmd = tokens[idx];
  const base = path.basename(cmd);
  if (cmd === "eval") {
    const joined = tokens.slice(idx + 1).join(" ");
    if (/(?:^|\s|\/)metafs(?:\s|$)/.test(joined)) {
      return { deny: "MetaFS jail: `eval` invoking `metafs` is forbidden inside a jailed workspace." };
    }
  }

  const shellScript = getShellCommandArg(tokens, idx);
  if (shellScript !== null) {
    return checkChainedMetafs(shellScript, jail, depth + 1);
  }

  if (cmd !== "metafs" && base !== "metafs") {
    return null;
  }

  let subIdx = idx + 1;
  while (subIdx < tokens.length && (tokens[subIdx] === "--json" || tokens[subIdx] === "--dry-run")) {
    subIdx += 1;
  }
  if (subIdx >= tokens.length) {
    return { deny: "MetaFS jail: bare `metafs` invocation is not allowed." };
  }

  const subcmd = tokens[subIdx];
  if (ALLOWED_METAFS_INFO_FLAGS.has(subcmd)) {
    return { allow: true };
  }
  if (FORBIDDEN_METAFS_SUBCMDS.has(subcmd)) {
    return { deny: `MetaFS jail: \`metafs ${subcmd}\` is forbidden inside a jailed workspace.` };
  }
  if (ALLOWED_METAFS_GLOBAL_SUBCMDS.has(subcmd)) {
    return { allow: true };
  }
  if (ALLOWED_METAFS_WS_SUBCMDS.has(subcmd)) {
    const subArgs = tokens.slice(subIdx + 1);
    const parsed = parseWsSubcmdArgs(subcmd, subArgs);
    if (parsed.error) {
      return { deny: parsed.error };
    }
    if (parsed.targetWs !== jail.ws) {
      return {
        deny: `MetaFS jail: \`metafs ${subcmd}\` is restricted to workspace \`${jail.ws}\` (got \`${parsed.targetWs || "missing"}\`).`,
      };
    }
    if ((subcmd === "exec" || subcmd === "env") && jail.shim === "readonly" && parsed.gitShim === "off") {
      return { deny: "MetaFS jail: downgrading `--git-shim=readonly` to `--git-shim=off` is forbidden." };
    }
    if (subcmd === "exec") {
      if (parsed.sepIdx < 0 || parsed.sepIdx + 1 >= subArgs.length) {
        return { deny: "MetaFS jail: `metafs exec` requires `-- <cmd...>`." };
      }
      const innerTokens = subArgs.slice(parsed.sepIdx + 1);
      const innerWt = detectWorktreeIntercept("run_command", { CommandLine: innerTokens.join(" ") });
      if (innerWt) {
        return { deny: innerWt.reason };
      }
      const innerCheck = inspectTokens(innerTokens, jail, depth + 1);
      if (innerCheck?.deny) return innerCheck;
    }
    return { allow: true };
  }
  return { deny: `MetaFS jail: \`metafs ${subcmd}\` is not allowed inside a jailed workspace.` };
}

function stripLeadingGrouping(segment) {
  let trimmed = segment.trim();
  while (trimmed.startsWith("(") || trimmed.startsWith("{")) {
    trimmed = trimmed.slice(1).trim();
  }
  while (trimmed.endsWith(")") || trimmed.endsWith("}")) {
    const closeCh = trimmed[trimmed.length - 1];
    const openCh = closeCh === ")" ? "(" : "{";
    const opens = (trimmed.match(new RegExp(escapeRegExp(openCh), "g")) || []).length;
    const closes = (trimmed.match(new RegExp(escapeRegExp(closeCh), "g")) || []).length;
    if (closes > opens) {
      trimmed = trimmed.slice(0, -1).trim();
    } else {
      break;
    }
  }
  return trimmed;
}

function inspectMetafsInvocation(segment, jail, depth = 0) {
  const trimmed = stripLeadingGrouping(segment);
  if (!trimmed) return null;

  const tokens = tokenizeSimple(trimmed);
  if (!tokens) {
    if (/(?:^|\s|\/)metafs(?:\s|$)/.test(trimmed)) {
      return { deny: "MetaFS jail: could not safely parse metafs command." };
    }
    return null;
  }
  return inspectTokens(tokens, jail, depth);
}

const LIGHTWEIGHT_READONLY_CMDS = new Set([
  "rg",
  "grep",
  "egrep",
  "fgrep",
  "ls",
  "ll",
  "la",
  "cat",
  "head",
  "tail",
  "wc",
  "stat",
  "file",
  "diff",
  "cmp",
  "pwd",
  "printenv",
  "which",
  "type",
  "dirname",
  "basename",
  "realpath",
  "readlink",
  "tree",
  "tr",
  "cut",
  "sort",
  "uniq",
  "nl",
  "fd",
  "echo",
  "printf",
  "true",
  "false",
]);

const FIND_MUTATING_FLAGS = new Set([
  "-exec",
  "-execdir",
  "-ok",
  "-okdir",
  "-delete",
  "-fprint",
  "-fprint0",
  "-fprintf",
  "-fls",
]);

function splitReadonlySegments(rawCmd) {
  const segments = [];
  let cur = "";
  let quote = null;
  for (let i = 0; i < rawCmd.length; i += 1) {
    const ch = rawCmd[i];
    if (quote) {
      cur += ch;
      if (quote === '"') {
        if (ch === "\\" && i + 1 < rawCmd.length) {
          i += 1;
          cur += rawCmd[i];
          continue;
        }
        if (ch === "`" || (ch === "$" && rawCmd[i + 1] === "(")) {
          return null;
        }
      }
      if (ch === quote) quote = null;
      continue;
    }
    if (ch === "'" || ch === '"') {
      quote = ch;
      cur += ch;
      continue;
    }
    if (ch === "\\" && i + 1 < rawCmd.length) {
      cur += ch;
      i += 1;
      cur += rawCmd[i];
      continue;
    }
    if (ch === ">" || ch === "<" || ch === "`" || ch === "\n" || ch === "\r" || ch === "(" || ch === ")") {
      return null;
    }
    if (ch === "$" && rawCmd[i + 1] === "(") {
      return null;
    }
    if (ch === "&") {
      if (rawCmd[i + 1] === "&") {
        segments.push(cur);
        cur = "";
        i += 1;
        continue;
      }
      return null;
    }
    if (ch === "|") {
      segments.push(cur);
      cur = "";
      if (rawCmd[i + 1] === "|") i += 1;
      continue;
    }
    if (ch === ";") {
      segments.push(cur);
      cur = "";
      continue;
    }
    cur += ch;
  }
  if (quote) return null;
  segments.push(cur);
  const nonEmpty = segments.map((s) => s.trim()).filter((s) => s.length > 0);
  return nonEmpty.length > 0 ? nonEmpty : null;
}

function isLightweightReadonlyShellCmd(rawCmd, jail) {
  const segments = splitReadonlySegments(rawCmd);
  if (!segments) return false;
  for (const seg of segments) {
    const tokens = tokenizeSimple(seg);
    if (!tokens || tokens.length === 0) return false;
    const idx = peelCommandWrappers(tokens);
    if (idx >= tokens.length) {
      if (path.basename(tokens[tokens.length - 1]) === "env") continue;
      return false;
    }
    if (getShellCommandArg(tokens, idx) !== null) return false;
    const base = path.basename(tokens[idx]);
    const cmdArgs = tokens.slice(idx + 1);
    if (LIGHTWEIGHT_READONLY_CMDS.has(base)) continue;
    if (base === "env") {
      if (cmdArgs.length > 0) return false;
      continue;
    }
    if (base === "git") {
      if (jail.shim !== "readonly") return false;
      continue;
    }
    if (base === "find") {
      if (cmdArgs.some((t) => FIND_MUTATING_FLAGS.has(t))) return false;
      continue;
    }
    if (base === "sed") {
      let hasQuiet = false;
      let hasInPlace = false;
      for (const tok of cmdArgs) {
        if (tok === "--") break;
        if (tok === "-n" || tok === "--quiet" || tok === "--silent" || /^-[A-Za-z]*n[A-Za-z]*$/.test(tok)) {
          hasQuiet = true;
        }
        if (tok === "-i" || tok.startsWith("-i") || tok === "--in-place" || tok.startsWith("--in-place=") || /^-[A-Za-z]*i/.test(tok)) {
          hasInPlace = true;
          break;
        }
      }
      if (!hasQuiet || hasInPlace) return false;
      continue;
    }
    return false;
  }
  return true;
}

function checkChainedMetafs(rawCmd, jail, depth = 0) {
  if (depth > 3) {
    return { deny: "MetaFS jail: nested command depth exceeded (fail-closed)." };
  }
  const segments = rawCmd.split(/&&|\|\||[;|\r\n`]|\$\(/);
  for (const seg of segments) {
    const check = inspectMetafsInvocation(seg, jail, depth);
    if (check?.deny) return check;
  }
  return null;
}

export function evaluateJailToolCall(toolName, args, jail, callerCwd = "") {
  if (!jail || jail.invalid === true) {
    return { decision: "deny", reason: jail?.reason || "MetaFS jail: invalid jail state (fail-closed)." };
  }
  if (jail.missingWork === true) {
    return {
      decision: "deny",
      reason: `MetaFS jail: workspace \`${jail.ws || "unknown"}\` work_path no longer exists (fail-closed).`,
    };
  }

  const name = String(toolName || "");
  const a = args && typeof args === "object" && !Array.isArray(args) ? args : {};
  const roots = computeJailRoots(jail);

  // Deny control-plane, orchestration, nested agent spawning, and MetaFS MCP tools inside jailed conversations.
  if (/swarm/i.test(name) || /subagent/i.test(name) || name === "run_workflow" || /metafs/i.test(name)) {
    return {
      decision: "deny",
      reason: `MetaFS jail: \`${name}\` is forbidden inside a jailed workspace.`,
    };
  }
  if (name === "call_mcp_tool") {
    const serverName = a.ServerName;
    if (typeof serverName !== "string" || !serverName || /metafs|agy-fast/i.test(serverName)) {
      return {
        decision: "deny",
        reason: `MetaFS jail: \`call_mcp_tool\` for server \`${typeof serverName === "string" ? serverName : "unknown"}\` is forbidden inside a jailed workspace.`,
      };
    }
    return { decision: "allow" };
  }

  if (READ_FILE_TOOLS.has(name) || WRITE_FILE_TOOLS.has(name)) {
    const writeMode = WRITE_FILE_TOOLS.has(name);
    const overwrite = {};
    let changed = false;
    let sawPathKey = false;
    for (const key of FILE_PATH_KEYS) {
      if (!(key in a) || a[key] === undefined) continue;
      if (typeof a[key] !== "string" || a[key].length === 0) {
        if (writeMode) {
          return { decision: "deny", reason: `MetaFS jail: malformed \`${key}\` on \`${name}\` (fail-closed).` };
        }
        continue;
      }
      sawPathKey = true;
      const res = evaluatePath(a[key], jail, roots, { writeMode, baseDir: roots.hostRoot });
      if (res.deny) return { decision: "deny", reason: res.deny };
      if (res.remapped) {
        overwrite[key] = res.remapped;
        changed = true;
      }
    }
    if (writeMode && !sawPathKey) {
      return { decision: "deny", reason: `MetaFS jail: missing target path on \`${name}\` (fail-closed).` };
    }
    return changed ? { decision: "allow", overwrite } : { decision: "allow" };
  }

  if (/agy-fast/i.test(name)) {
    if (/run_checks/i.test(name)) {
      return {
        decision: "deny",
        reason: "MetaFS jail: `agy-fast` `run_checks` is forbidden inside a jailed workspace; use `run_command` (wrapped in `metafs exec`).",
      };
    }
    const isApplyEdits = /apply_edits/i.test(name);
    if (isApplyEdits) {
      if (a.verify !== undefined && a.verify !== null && String(a.verify).trim() !== "") {
        return {
          decision: "deny",
          reason: "MetaFS jail: `apply_edits` inline `verify` shell command is forbidden inside a jailed workspace; run tests via `run_command`.",
        };
      }
      if (!Array.isArray(a.edits)) {
        return {
          decision: "deny",
          reason: "MetaFS jail: `apply_edits` requires an array `edits` parameter (fail-closed).",
        };
      }
    }
    for (const arrKey of ["paths", "outlines", "lineRanges", "edits", "queries", "slices"]) {
      if (a[arrKey] !== undefined && !Array.isArray(a[arrKey])) {
        return {
          decision: "deny",
          reason: `MetaFS jail: \`${arrKey}\` must be an array (fail-closed).`,
        };
      }
    }
    if (a.cwd !== undefined && typeof a.cwd !== "string") {
      return { decision: "deny", reason: "MetaFS jail: malformed `cwd` on `agy-fast` call (fail-closed)." };
    }

    const overwrite = {};
    const rawCwd = typeof a.cwd === "string" && a.cwd.length > 0 ? a.cwd : roots.hostRoot;
    let effectiveCwd = roots.workRoot;

    if (typeof a.cwd !== "string" || a.cwd.length === 0) {
      overwrite.cwd = roots.workRoot;
    } else {
      const cwdRes = evaluatePath(a.cwd, jail, roots, { writeMode: isApplyEdits, baseDir: roots.hostRoot });
      if (cwdRes.deny) return { decision: "deny", reason: cwdRes.deny };
      if (cwdRes.remapped) {
        overwrite.cwd = cwdRes.remapped;
        effectiveCwd = cwdRes.remapped;
      } else {
        effectiveCwd = cwdRes.effective || a.cwd;
      }
    }

    for (const listKey of ["paths", "outlines"]) {
      if (!Array.isArray(a[listKey])) continue;
      const cloned = structuredClone(a[listKey]);
      let changed = false;
      for (let i = 0; i < cloned.length; i += 1) {
        if (typeof cloned[i] !== "string") {
          return { decision: "deny", reason: `MetaFS jail: non-string entry in \`${listKey}\` (fail-closed).` };
        }
        const res = remapAgyFastPath(cloned[i], jail, roots, rawCwd, effectiveCwd, false);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) {
          cloned[i] = res.remapped;
          changed = true;
        }
      }
      if (changed) overwrite[listKey] = cloned;
    }

    if (Array.isArray(a.lineRanges)) {
      const cloned = structuredClone(a.lineRanges);
      let changed = false;
      for (let i = 0; i < cloned.length; i += 1) {
        if (typeof cloned[i] !== "string") {
          return { decision: "deny", reason: "MetaFS jail: non-string entry in `lineRanges` (fail-closed)." };
        }
        const rangeMatch = cloned[i].match(/^(.*?)(:\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*)$/);
        const targetPath = rangeMatch ? rangeMatch[1] : cloned[i];
        const suffix = rangeMatch ? rangeMatch[2] : "";
        const res = remapAgyFastPath(targetPath, jail, roots, rawCwd, effectiveCwd, false);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) {
          cloned[i] = `${res.remapped}${suffix}`;
          changed = true;
        }
      }
      if (changed) overwrite.lineRanges = cloned;
    }

    if (Array.isArray(a.edits)) {
      const cloned = structuredClone(a.edits);
      let changed = false;
      for (const item of cloned) {
        if (!item || typeof item !== "object" || Array.isArray(item) || typeof item.path !== "string" || item.path.length === 0) {
          return { decision: "deny", reason: "MetaFS jail: malformed entry in `edits` (fail-closed)." };
        }
        const res = remapAgyFastPath(item.path, jail, roots, rawCwd, effectiveCwd, true);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) {
          item.path = res.remapped;
          changed = true;
        }
      }
      if (changed) overwrite.edits = cloned;
    }

    for (const objListKey of ["queries", "slices"]) {
      if (!Array.isArray(a[objListKey])) continue;
      const cloned = structuredClone(a[objListKey]);
      let changed = false;
      for (const item of cloned) {
        if (!item || typeof item !== "object" || Array.isArray(item)) continue;
        if (objListKey === "queries" && item.type === "git" && typeof item.pattern === "string") {
          if (/(?:^|\s)(?:-C|--git-dir|--work-tree)(?:=|\s|$)/.test(item.pattern)) {
            return { decision: "deny", reason: "MetaFS jail: `git` query flags `-C`/`--git-dir`/`--work-tree` are forbidden." };
          }
          if (containsForbiddenShellPath(item.pattern, jail, roots)) {
            return { decision: "deny", reason: HOST_PATH_DENY_REASON };
          }
        }
        if (typeof item.path !== "string" || item.path.length === 0) continue;
        const res = remapAgyFastPath(item.path, jail, roots, rawCwd, effectiveCwd, false);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) {
          item.path = res.remapped;
          changed = true;
        }
      }
      if (changed) overwrite[objListKey] = cloned;
    }

    return Object.keys(overwrite).length > 0 ? { decision: "allow", overwrite } : { decision: "allow" };
  }

  if (SHELL_TOOLS.has(name)) {
    let cmdKey = "CommandLine";
    let foundKey = false;
    for (const k of SHELL_CMD_KEYS) {
      if (k in a && a[k] !== undefined) {
        if (typeof a[k] !== "string") {
          return { decision: "deny", reason: `MetaFS jail: malformed \`${k}\` on \`${name}\` (fail-closed).` };
        }
        cmdKey = k;
        foundKey = true;
        break;
      }
    }
    const rawCmd = foundKey ? a[cmdKey] : "";
    const worktreeIntercept = detectWorktreeIntercept("run_command", { CommandLine: rawCmd });
    if (worktreeIntercept) {
      return { decision: "deny", reason: worktreeIntercept.reason };
    }
    if (!rawCmd.trim()) {
      return { decision: "allow" };
    }

    if (containsForbiddenShellPath(rawCmd, jail, roots)) {
      return { decision: "deny", reason: HOST_PATH_DENY_REASON };
    }

    const callerReal =
      typeof callerCwd === "string" && callerCwd.trim()
        ? safeRealOrResolved(callerCwd.trim())
        : "";
    const needsHostCd = Boolean(
      callerReal && callerReal !== roots.hostReal && callerReal !== roots.workReal
    );
    const cdPrefix = needsHostCd ? `cd ${shellSingleQuote(roots.hostReal)} && ` : "";

    if (!CHAIN_META_RE.test(rawCmd)) {
      const metafsCheck = inspectMetafsInvocation(rawCmd, jail, 0);
      if (metafsCheck) {
        if (metafsCheck.deny) {
          return { decision: "deny", reason: metafsCheck.deny };
        }
        return needsHostCd
          ? { decision: "allow", overwrite: { [cmdKey]: `${cdPrefix}${rawCmd}` } }
          : { decision: "allow" };
      }
    }

    const chainedCheck = checkChainedMetafs(rawCmd, jail, 0);
    if (chainedCheck?.deny) {
      return { decision: "deny", reason: chainedCheck.deny };
    }

    const noSlotFlag = isLightweightReadonlyShellCmd(rawCmd, jail) ? " --no-slot" : "";
    return {
      decision: "allow",
      overwrite: {
        [cmdKey]: `${cdPrefix}metafs exec ${jail.ws}${noSlotFlag} --git-shim=${jail.shim} -- sh -c ${shellSingleQuote(rawCmd)}`,
      },
    };
  }

  return { decision: "allow" };
}
