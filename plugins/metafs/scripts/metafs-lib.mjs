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
    if (fs.existsSync(path.join(cur, ".git"))) return cur;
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

export function isMetaFsRepoSync(startDir) {
  const gitRoot = findGitRoot(startDir);
  if (!gitRoot) return { initialized: false, gitRoot: null, bin: null, lsRes: null };
  const bin = resolveMetafsBin();
  if (!bin) return { initialized: false, gitRoot, bin: null, lsRes: null };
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
  ownerScope,
  doneCriteria,
  gitShim = "readonly",
  metafsBin = "metafs",
}) {
  const shimMode = gitShim === "off" ? "off" : "readonly";
  const shimFlag = shimMode === "off" ? "--git-shim=off" : "--git-shim=readonly";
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
  } else {
    bindingLines.push("- Bindings: none (legacy slot=null)");
  }

  const lines = [
    jailMarker,
    `You are working in isolated MetaFS workspace \`${name}\` (spawned with \`workspace: "inherit"\` — zero git worktree).`,
    "",
    "### Workspace Isolation Rules (STRICT)",
    `- **Your workspace root**: \`${workPath}\``,
    `- **Host repo redline**: NEVER read, search, edit, write, or run mutating commands against \`${hostRoot}\`. Every file path passed to \`read_file\` / \`edit_file\` / \`write_file\` MUST start with \`${workPath}/\`.`,
    `- **No nested \`.git\`**: \`${workPath}\` intentionally has no \`.git\` directory; never run \`git init\`.`,
    `- **Shell execution**: Run all builds, tests, and tools inside MetaFS via:`,
    `  \`${metafsBin} exec ${name} ${shimFlag} -- <cmd...>\``,
    `  (Use \`--no-slot\` ONLY for long-lived shells/dev servers; keep default pooled \`exec\` for leaf builds/tests. Under \`--git-shim=readonly\`, mutating \`git\` commands exit 126.)`,
    ...bindingLines,
    "- Override any hardcoded repo ports/DB schemas via CLI flags or env vars from bindings; never write allocated ports/slots into tracked files.",
    "",
    "### Ownership",
    ownerScope,
    "",
    "### Done Criteria & Handoff",
    doneCriteria,
    `1. When finished and verified, snapshot your workspace cleanly:`,
    `   \`${metafsBin} snap ${name} -m "<concise summary>" --json\``,
    `2. Do NOT export, merge, push, or touch \`${hostRoot}\`.`,
    `3. Post \`@coordinator [done] ws=${name} snap=<seq/sha> <concise summary + verification results>\` to the board.`,
  ];
  return lines.join("\n");
}

const JAIL_SYSTEM_MSG_RE = /\[Message\][^\n]*sender=[^\n]*content=\[metafs-jail v1\s+([^\]]+)\]/;
const JAIL_MARKER_RE = /\[metafs-jail v1\s+([^\]]+)\]/;
const SAFE_WS_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const SAFE_NODE_ID_RE = /^[A-Za-z0-9._-]*$/;
const FILE_TOOLS = new Set([
  "read_file",
  "edit_file",
  "write_file",
  "view_file",
  "write_to_file",
  "replace_file_content",
  "multi_replace_file_content",
]);
const FILE_PATH_KEYS = ["Path", "AbsolutePath", "TargetFile"];
const CHAIN_META_RE = /;|\|\||&&|\||\$\(|`|[\r\n]/;
const ALLOWED_METAFS_GLOBAL_SUBCMDS = new Set(["diff", "show", "ls", "refs", "leases", "ops"]);
const ALLOWED_METAFS_WS_SUBCMDS = new Set(["exec", "snap", "status"]);
const ALLOWED_METAFS_INFO_FLAGS = new Set(["--version", "-V", "--help", "-h"]);
const FORBIDDEN_METAFS_SUBCMDS = new Set(["rm", "export", "restore", "sys", "create", "pin", "unpin", "fork", "try"]);
const METAFS_EXEC_VALUE_FLAGS = new Set(["--git-shim", "--jobs", "-j", "--cwd"]);
const METAFS_EXEC_BOOL_FLAGS = new Set(["--no-slot", "--json", "--dry-run", "--quiet", "-q"]);
const METAFS_SNAP_VALUE_FLAGS = new Set(["-m", "--message"]);
const METAFS_SNAP_BOOL_FLAGS = new Set(["--json", "--dry-run"]);
const METAFS_STATUS_BOOL_FLAGS = new Set(["--json", "--dry-run"]);
const HOST_PATH_DENY_REASON =
  "MetaFS jail: shell command references host repo path; use relative paths (auto-executed inside work_path) or work_path directly.";

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function shellSingleQuote(str) {
  return `'${String(str).replace(/'/g, "'\\''")}'`;
}

function isInside(p, dir) {
  const r = path.resolve(p);
  const d = path.resolve(dir);
  if (r === d) return true;
  return r.startsWith(d.endsWith(path.sep) ? d : d + path.sep);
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
  const cacheDir = process.env.METAFS_JAIL_CACHE_DIR || path.join(os.tmpdir(), "metafs-jail-cache");
  return path.join(cacheDir, `${safeConvId}.json`);
}

function writeJailCache(cachePath, record) {
  if (!cachePath) return;
  try {
    fs.mkdirSync(path.dirname(cachePath), { recursive: true });
    const tmpPath = `${cachePath}.${process.pid}.tmp`;
    fs.writeFileSync(tmpPath, JSON.stringify(record), "utf8");
    fs.renameSync(tmpPath, cachePath);
  } catch {
    // best effort only
  }
}

function readFirstLines(filePath, maxLines = 12, maxBytes = 512 * 1024) {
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
            if (typeof cached.work === "string" && cached.work && fs.existsSync(cached.work)) {
              return cached;
            }
            return null;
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
  const lines = readFirstLines(transcriptPath, 12);
  if (!lines) return null;

  let parsedLines = 0;
  let sawModel = false;
  for (const line of lines) {
    let obj;
    try {
      obj = JSON.parse(line);
    } catch {
      continue;
    }
    if (!obj || typeof obj !== "object") continue;
    parsedLines += 1;
    if (obj.source === "MODEL") sawModel = true;
    if (obj.source === "SYSTEM" && obj.type === "SYSTEM_MESSAGE" && typeof obj.content === "string") {
      const m = obj.content.match(JAIL_SYSTEM_MSG_RE);
      if (m) {
        const jail = parseJailMarker(`[metafs-jail v1 ${m[1]}]`);
        if (jail && fs.existsSync(jail.work)) {
          const record = { jailed: true, ...jail };
          writeJailCache(cachePath, record);
          return record;
        }
      }
    }
  }

  if (parsedLines >= 4 || sawModel) {
    writeJailCache(cachePath, { jailed: false });
  }
  return null;
}

function remapPath(raw, jail) {
  if (typeof raw !== "string" || raw.length === 0) return { unchanged: true };
  const hostRoot = path.resolve(jail.host);
  const workRoot = path.resolve(jail.work);
  const resolved = path.isAbsolute(raw) ? path.resolve(raw) : path.resolve(hostRoot, raw);
  const hostGit = path.join(hostRoot, ".git");
  if (isInside(resolved, hostGit)) {
    return { deny: "MetaFS jail: direct access to host .git is forbidden." };
  }
  if (isInside(resolved, workRoot)) {
    return { unchanged: true };
  }
  if (isInside(resolved, hostRoot)) {
    return { remapped: path.join(workRoot, path.relative(hostRoot, resolved)) };
  }
  return { unchanged: true };
}

function remapAgyFastPath(raw, jail, rawCwd, effectiveCwd) {
  if (typeof raw !== "string" || raw.length === 0) return { unchanged: true };
  if (path.isAbsolute(raw)) {
    return remapPath(raw, jail);
  }
  const hostGit = path.join(path.resolve(jail.host), ".git");
  if (isInside(path.resolve(rawCwd, raw), hostGit) || isInside(path.resolve(effectiveCwd, raw), hostGit)) {
    return { deny: "MetaFS jail: direct access to host .git is forbidden." };
  }
  return { unchanged: true };
}

function containsHostOutsideWork(rawCmd, jail) {
  if (!jail.host) return false;
  const host = path.resolve(jail.host);
  const work = path.resolve(jail.work);
  if (host === path.sep) return false;
  const workRe = new RegExp(`${escapeRegExp(work)}(?=$|[\\s/'";&|)<>:,}])`, "g");
  const withoutWork = rawCmd.replace(workRe, "__METAFS_WORK__");
  const hostRe = new RegExp(`(?:^|[\\s'"=:,;&|(<])${escapeRegExp(host)}(?=$|[\\s/'";&|)<>:,}])`);
  return hostRe.test(withoutWork);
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

function extractTargetWs(subcmd, args) {
  let valueFlags;
  let boolFlags;
  if (subcmd === "exec") {
    valueFlags = METAFS_EXEC_VALUE_FLAGS;
    boolFlags = METAFS_EXEC_BOOL_FLAGS;
  } else if (subcmd === "snap") {
    valueFlags = METAFS_SNAP_VALUE_FLAGS;
    boolFlags = METAFS_SNAP_BOOL_FLAGS;
  } else {
    valueFlags = new Set();
    boolFlags = METAFS_STATUS_BOOL_FLAGS;
  }
  for (let i = 0; i < args.length; i += 1) {
    const tok = args[i];
    if (tok === "--") return null;
    if (tok.startsWith("-")) {
      const eq = tok.indexOf("=");
      const flag = eq >= 0 ? tok.slice(0, eq) : tok;
      if (boolFlags.has(flag)) continue;
      if (valueFlags.has(flag)) {
        if (eq < 0) i += 1;
        continue;
      }
      return null;
    }
    return tok;
  }
  return null;
}

function inspectMetafsInvocation(segment, jail) {
  let trimmed = segment.trim();
  while (trimmed.startsWith("(")) trimmed = trimmed.slice(1).trim();
  if (!trimmed) return null;

  const tokens = tokenizeSimple(trimmed);
  if (!tokens) {
    if (/(?:^|\s|\/)metafs(?:\s|$)/.test(trimmed)) {
      return { deny: "MetaFS jail: could not safely parse metafs command." };
    }
    return null;
  }

  let idx = 0;
  if (tokens[idx] === "env") {
    idx += 1;
    while (idx < tokens.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(tokens[idx])) idx += 1;
  } else {
    while (idx < tokens.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(tokens[idx])) idx += 1;
  }
  if (idx >= tokens.length) return null;

  const cmd = tokens[idx];
  if (cmd !== "metafs" && path.basename(cmd) !== "metafs") {
    return null;
  }

  idx += 1;
  while (idx < tokens.length && tokens[idx] === "--json") {
    idx += 1;
  }
  if (idx >= tokens.length) {
    return { deny: "MetaFS jail: bare `metafs` invocation is not allowed." };
  }

  const subcmd = tokens[idx];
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
    const targetWs = extractTargetWs(subcmd, tokens.slice(idx + 1));
    if (targetWs !== jail.ws) {
      return {
        deny: `MetaFS jail: \`metafs ${subcmd}\` is restricted to workspace \`${jail.ws}\` (got \`${targetWs || "missing"}\`).`,
      };
    }
    return { allow: true };
  }
  return { deny: `MetaFS jail: \`metafs ${subcmd}\` is not allowed inside a jailed workspace.` };
}

function checkChainedMetafs(rawCmd, jail, depth = 0) {
  const segments = rawCmd.split(/&&|\|\||[;|\r\n`]|\$\(/);
  for (const seg of segments) {
    const check = inspectMetafsInvocation(seg, jail);
    if (check?.deny) return check;
    if (depth < 1) {
      const tokens = tokenizeSimple(seg.trim().replace(/^\(+\s*/, ""));
      if (
        tokens &&
        tokens.length >= 3 &&
        (tokens[0] === "sh" || tokens[0] === "bash" || tokens[0] === "zsh" ||
          ["sh", "bash", "zsh"].includes(path.basename(tokens[0]))) &&
        tokens[1] === "-c"
      ) {
        const nested = checkChainedMetafs(tokens[2], jail, depth + 1);
        if (nested?.deny) return nested;
      }
    }
  }
  return null;
}

export function evaluateJailToolCall(toolName, args, jail) {
  const name = String(toolName || "");
  const a = args && typeof args === "object" ? args : {};

  if (FILE_TOOLS.has(name)) {
    const overwrite = {};
    let changed = false;
    for (const key of FILE_PATH_KEYS) {
      if (typeof a[key] === "string" && a[key].length > 0) {
        const res = remapPath(a[key], jail);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) {
          overwrite[key] = res.remapped;
          changed = true;
        }
      }
    }
    return changed ? { decision: "allow", overwrite } : { decision: "allow" };
  }

  if (/agy-fast/i.test(name)) {
    const overwrite = {};
    const rawCwd = typeof a.cwd === "string" && a.cwd.length > 0 ? a.cwd : jail.host;
    let effectiveCwd = jail.work;

    if (typeof a.cwd !== "string" || a.cwd.length === 0) {
      overwrite.cwd = jail.work;
    } else {
      const cwdRes = remapPath(a.cwd, jail);
      if (cwdRes.deny) return { decision: "deny", reason: cwdRes.deny };
      if (cwdRes.remapped) {
        overwrite.cwd = cwdRes.remapped;
        effectiveCwd = cwdRes.remapped;
      } else {
        effectiveCwd = a.cwd;
      }
    }

    for (const listKey of ["paths", "outlines"]) {
      if (!Array.isArray(a[listKey])) continue;
      const cloned = structuredClone(a[listKey]);
      let changed = false;
      for (let i = 0; i < cloned.length; i += 1) {
        if (typeof cloned[i] !== "string") continue;
        const res = remapAgyFastPath(cloned[i], jail, rawCwd, effectiveCwd);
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
        if (typeof cloned[i] !== "string") continue;
        const rangeMatch = cloned[i].match(/^(.*?)(:\d+(?:-\d+)?)$/);
        const targetPath = rangeMatch ? rangeMatch[1] : cloned[i];
        const suffix = rangeMatch ? rangeMatch[2] : "";
        const res = remapAgyFastPath(targetPath, jail, rawCwd, effectiveCwd);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) {
          cloned[i] = `${res.remapped}${suffix}`;
          changed = true;
        }
      }
      if (changed) overwrite.lineRanges = cloned;
    }

    for (const objListKey of ["edits", "queries", "slices"]) {
      if (!Array.isArray(a[objListKey])) continue;
      const cloned = structuredClone(a[objListKey]);
      let changed = false;
      for (const item of cloned) {
        if (!item || typeof item !== "object" || typeof item.path !== "string") continue;
        const res = remapAgyFastPath(item.path, jail, rawCwd, effectiveCwd);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) {
          item.path = res.remapped;
          changed = true;
        }
      }
      if (changed) overwrite[objListKey] = cloned;
    }

    if (Array.isArray(a.commands)) {
      const cloned = structuredClone(a.commands);
      let changed = false;
      for (const cmdItem of cloned) {
        if (!cmdItem || typeof cmdItem !== "object" || typeof cmdItem.cwd !== "string" || cmdItem.cwd.length === 0) {
          continue;
        }
        const res = remapPath(cmdItem.cwd, jail);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) {
          cmdItem.cwd = res.remapped;
          changed = true;
        }
      }
      if (changed) overwrite.commands = cloned;
    }

    return Object.keys(overwrite).length > 0 ? { decision: "allow", overwrite } : { decision: "allow" };
  }

  if (/swarm/i.test(name) || /subagent/i.test(name)) {
    const ws = String(a.workspace ?? a.Workspace ?? "").toLowerCase();
    if (ws === "share" || ws === "branch") {
      return {
        decision: "deny",
        reason: `MetaFS jail: spawning nested workers or subagents with workspace="${ws}" is forbidden inside a jailed workspace; use "inherit".`,
      };
    }
    return { decision: "allow" };
  }

  if (name === "run_command") {
    const rawCmd = String(a.CommandLine ?? a.command ?? a.cmd ?? "");
    const worktreeIntercept = detectWorktreeIntercept(name, a);
    if (worktreeIntercept) {
      return { decision: "deny", reason: worktreeIntercept.reason };
    }
    if (!rawCmd.trim()) {
      return { decision: "allow" };
    }

    if (!CHAIN_META_RE.test(rawCmd)) {
      const metafsCheck = inspectMetafsInvocation(rawCmd, jail);
      if (metafsCheck) {
        if (metafsCheck.deny) {
          return { decision: "deny", reason: metafsCheck.deny };
        }
        if (containsHostOutsideWork(rawCmd, jail)) {
          return { decision: "deny", reason: HOST_PATH_DENY_REASON };
        }
        return { decision: "allow" };
      }
    }

    if (containsHostOutsideWork(rawCmd, jail)) {
      return { decision: "deny", reason: HOST_PATH_DENY_REASON };
    }

    const chainedCheck = checkChainedMetafs(rawCmd, jail);
    if (chainedCheck?.deny) {
      return { decision: "deny", reason: chainedCheck.deny };
    }

    return {
      decision: "allow",
      overwrite: {
        CommandLine: `metafs exec ${jail.ws} --git-shim=${jail.shim} -- sh -c ${shellSingleQuote(rawCmd)}`,
      },
    };
  }

  return { decision: "allow" };
}
