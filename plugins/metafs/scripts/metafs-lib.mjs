import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFile, execFileSync } from "node:child_process";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const wordSet = (s) => new Set(s.trim().split(/\s+/).filter(Boolean));
const baseName = (s) => { const i = s.lastIndexOf("/"); return i >= 0 ? s.slice(i + 1) : s; };
const shellSingleQuote = (str) => `'${String(str).replace(/'/g, "'\\''")}'`;
const parseJsonSafe = (raw) => { try { return raw && raw.trim() ? JSON.parse(raw) : null; } catch { return null; } };
const pathExistsSafe = (p) => { try { return typeof p === "string" && p.length > 0 && fs.existsSync(p); } catch { return false; } };
const isInsideResolved = (p, dir) => p === dir || p.startsWith(dir.endsWith(path.sep) ? dir : dir + path.sep);
const isInside = (p, dir) => isInsideResolved(path.resolve(p), path.resolve(dir));
const jailDeny = (msg) => ({ deny: `MetaFS jail: ${msg}` });
const fmtSnippet = (s, max = 96) => {
  const clean = String(s ?? "").replace(/\s+/g, " ").trim();
  return clean.length > max ? `${clean.slice(0, max - 3)}...` : clean;
};
const shortStateDigest = (d) =>
  typeof d === "string" && d ? (d.startsWith("dirty:") ? d.slice(0, 18) : d.slice(0, 12)) : "unknown";
const shortSeedsDigest = (d) =>
  typeof d === "string" && d ? d.slice(0, 12) : "unavailable";
const writeU64LE = (n) => {
  const b = Buffer.allocUnsafe(8);
  b.writeBigUInt64LE(BigInt(n), 0);
  return b;
};

export function computeCommandId(argv) {
  const h = crypto.createHash("sha256");
  h.update(writeU64LE(argv.length));
  for (const arg of argv) {
    const ab = Buffer.from(String(arg), "utf8");
    h.update(writeU64LE(ab.length));
    h.update(ab);
  }
  return h.digest("hex").slice(0, 16);
}

export function computeScopedCommandId(gitShim, argv) {
  const h = crypto.createHash("sha256");
  h.update("metafs-cmd-v2");
  const sb = Buffer.from(String(gitShim || "off"), "utf8");
  h.update(writeU64LE(sb.length));
  h.update(sb);
  h.update(writeU64LE(argv.length));
  for (const arg of argv) {
    const ab = Buffer.from(String(arg), "utf8");
    h.update(writeU64LE(ab.length));
    h.update(ab);
  }
  return h.digest("hex").slice(0, 16);
}

export function sanitizeCommandPreview(argv) {
  const parts = [];
  let inLeadingEnv = true;
  for (const raw of argv) {
    const arg = String(raw);
    if (inLeadingEnv && (arg === "env" || arg === "/usr/bin/env")) parts.push(arg);
    else if (inLeadingEnv && /^[A-Za-z_][A-Za-z0-9_]*=/.test(arg)) parts.push(`${arg.slice(0, arg.indexOf("=") + 1)}***`);
    else { inLeadingEnv = false; parts.push(arg); }
  }
  const joined = parts.join(" "), buf = Buffer.from(joined, "utf8");
  if (buf.length <= 240) return joined;
  let end = 240;
  while (end > 0 && (buf[end] & 0xc0) === 0x80) end -= 1;
  if (end < buf.length && (buf[end] & 0x80) !== 0) {
    const b0 = buf[end];
    const seqLen = (b0 & 0xe0) === 0xc0 ? 2 : (b0 & 0xf0) === 0xe0 ? 3 : (b0 & 0xf8) === 0xf0 ? 4 : 1;
    if (end + seqLen > 240) return buf.subarray(0, end).toString("utf8");
  }
  return buf.subarray(0, 240).toString("utf8");
}

// 1. MetaFS Binary Discovery, Repo Probing & Worker Brief
export function resolveMetafsBin() {
  const home = os.homedir(), seen = new Set();
  const cands = [
    process.env.METAFS_BIN, ...(process.env.PATH || "").split(path.delimiter).filter(Boolean).map((d) => path.join(d, "metafs")),
    home && path.join(home, ".local", "bin", "metafs"), process.env.PLUGIN_DATA && path.join(process.env.PLUGIN_DATA, "bin", "metafs"),
    "/usr/local/bin/metafs", "/opt/homebrew/bin/metafs",
  ];
  for (const c of cands) {
    if (!c) continue;
    const r = path.resolve(c);
    if (!seen.has(r) && (seen.add(r), true)) try { if (fs.statSync(r).isFile() && (fs.accessSync(r, fs.constants.X_OK), true)) return r; } catch { /* skip */ }
  }
  return null;
}

function isMetafsBarrierDir(dir) {
  const realRes = resolveRealPathFollowingDangling(dir);
  for (const cand of realRes.ok && realRes.real !== dir ? [dir, realRes.real] : [dir]) {
    const b = path.basename(cand);
    if (b === ".metafs" || (b === "nodes" && path.basename(path.dirname(cand)) === ".metafs")) return true;
  }
  try {
    const dotGit = path.join(dir, ".git"), st = fs.lstatSync(dotGit);
    return st.isFile() && st.size <= 4096 && /metafs[- ]barrier/i.test(fs.readFileSync(dotGit, "utf8"));
  } catch { return false; }
}

export function findGitRoot(startDir) {
  if (!startDir) return null;
  let cur;
  try {
    cur = path.resolve(startDir);
    if (!fs.existsSync(cur)) return null;
    if (!fs.statSync(cur).isDirectory()) cur = path.dirname(cur);
  } catch { return null; }
  for (let parent; ; cur = parent) {
    if (fs.existsSync(path.join(cur, ".git")) && !isMetafsBarrierDir(cur)) return cur;
    if ((parent = path.dirname(cur)) === cur) return null;
  }
}

const NO_BIN_RES = { ok: false, exitCode: 127, json: null, stdout: "", stderr: "metafs binary not found", bin: null };
const ensureJsonArg = (args) => (args.includes("--json") ? args : [...args, "--json"]);
function formatMetafsErr(err, bin, codeKey) {
  const stdout = typeof err?.stdout === "string" ? err.stdout : err?.stdout?.toString?.("utf8") || "";
  const stderr = typeof err?.stderr === "string" ? err.stderr : err?.stderr?.toString?.("utf8") || String(err?.message || err);
  const json = parseJsonSafe(stdout);
  return { ok: Boolean(json?.ok), exitCode: typeof err?.[codeKey] === "number" ? err[codeKey] : 1, json, stdout, stderr, bin };
}

export function runMetafsJsonSync(args, cwd, timeoutMs = 3000, extraEnv = null) {
  const bin = resolveMetafsBin();
  if (!bin) return { ...NO_BIN_RES };
  try {
    const env = extraEnv ? { ...process.env, ...extraEnv } : process.env;
    const stdout = execFileSync(bin, ensureJsonArg(args), { cwd, env, timeout: timeoutMs, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], maxBuffer: 8 * 1024 * 1024 });
    const json = parseJsonSafe(stdout);
    return { ok: Boolean(json?.ok), exitCode: 0, json, stdout, stderr: "", bin };
  } catch (err) { return formatMetafsErr(err, bin, "status"); }
}

export async function runMetafsJson(args, cwd, timeoutMs = 30000, extraEnv = null) {
  const bin = resolveMetafsBin();
  if (!bin) return { ...NO_BIN_RES };
  try {
    const env = extraEnv ? { ...process.env, ...extraEnv } : process.env;
    const { stdout, stderr } = await execFileAsync(bin, ensureJsonArg(args), { cwd, env, timeout: timeoutMs, encoding: "utf8", maxBuffer: 8 * 1024 * 1024 });
    const json = parseJsonSafe(stdout);
    return { ok: Boolean(json?.ok), exitCode: 0, json, stdout, stderr: stderr || "", bin };
  } catch (err) { return formatMetafsErr(err, bin, "code"); }
}

export async function runGitPorcelain(cwd, timeoutMs = 3000) {
  try {
    const { stdout } = await execFileAsync("git", ["status", "--porcelain"], { cwd, timeout: timeoutMs, encoding: "utf8", maxBuffer: 4 * 1024 * 1024 });
    const lines = stdout.split(/\r?\n/).filter(Boolean);
    return { ok: true, dirtyCount: lines.length, sample: lines.slice(0, 20) };
  } catch (err) { return { ok: false, dirtyCount: null, sample: [], error: String(err?.message || err) }; }
}

export const extractDeletedWorkspaces = (lsData) =>
  Array.isArray(lsData?.deleted_workspaces) ? lsData.deleted_workspaces : Array.isArray(lsData?.deleted) ? lsData.deleted : [];

export function extractRefsAndPins(refsData) {
  const refs = refsData && typeof refsData === "object" && !Array.isArray(refsData) ? refsData : {};
  const pins = Array.isArray(refs.refs) ? refs.refs.filter((r) => r && typeof r === "object" && r.kind === "pin") : Array.isArray(refs.pins) ? refs.pins : [];
  return { refs, pins };
}

export function isMetaFsRepoSync(startDir, opts = {}) {
  const gitRoot = findGitRoot(startDir), bin = gitRoot && fs.existsSync(path.join(gitRoot, ".metafs", "state.db")) ? resolveMetafsBin() : null;
  if (!gitRoot || !bin) return { initialized: false, gitRoot, bin: null, lsRes: null };
  if (opts.fast === true) return { initialized: true, gitRoot, bin, lsRes: null };
  const lsRes = runMetafsJsonSync(["ls"], gitRoot, 2500);
  return { initialized: Boolean(lsRes.ok && lsRes.json?.ok === true), gitRoot, bin, lsRes };
}

export function buildWorkerBrief({
  name, nodeId = "", hostRoot, workPath, bindings, warmCache = null, trajectory = null, ownerScope, doneCriteria, gitShim = "readonly", mode = "subagent", metafsBin = "metafs",
}) {
  const shimMode = gitShim === "off" ? "off" : "readonly", shimFlag = `--git-shim=${shimMode}`;
  const jailMarker = `[metafs-jail v1 ws=${name} node=${nodeId || ""} shim=${shimMode} host=${encodeURIComponent(hostRoot)} work=${encodeURIComponent(workPath)}]`;
  const bindingLines = [];
  if (bindings && typeof bindings === "object") {
    const pool = bindings.port_pool || {}, portBase = bindings.port_base ?? pool.base, stride = pool.stride;
    const portRange = typeof portBase === "number" && typeof stride === "number" ? `${portBase}..${portBase + stride - 1}` : "n/a";
    bindingLines.push(`- Slot/Namespace: slot=${bindings.slot ?? "null"}, namespace=${bindings.namespace ?? "n/a"}, port_range=${portRange}`);
    if (bindings.bindings_file) bindingLines.push(`- Bindings JSON (0444, read-only): \`${bindings.bindings_file}\``);
    const ports = bindings.ports && typeof bindings.ports === "object" ? Object.entries(bindings.ports) : [];
    if (ports.length) bindingLines.push(`- Allocated ports: ${ports.map(([k, v]) => `${k}=${v?.value ?? v}`).join(", ")}`);
    const slots = bindings.slots && typeof bindings.slots === "object" ? Object.entries(bindings.slots) : [];
    if (slots.length) bindingLines.push(`- Workspace slots (METAFS_SLOT_*): ${slots.map(([k, v]) => `${k}=${v}`).join(", ")}`);
  } else bindingLines.push("- Bindings: none (legacy slot=null)");
  if (Array.isArray(warmCache) && warmCache.length) bindingLines.push(`- Warm cache: ${warmCache.map((w) => `${w.path}=${w.status}(${w.reason})`).join(", ")}`);
  if (trajectory && typeof trajectory === "object") {
    const shortDigest = shortStateDigest(trajectory.state_digest);
    const shortSeeds = shortSeedsDigest(trajectory.seeds_digest);
    if (Array.isArray(trajectory.verified_commands) && trajectory.verified_commands.length > 0) {
      const cmds = trajectory.verified_commands.map((c) => `\`${c}\``).join(", ");
      bindingLines.push(
        `- Verified at birth (state=\`${shortDigest}\`, seeds=\`${shortSeeds}\`, shim=\`${shimMode}\`): ${cmds} — skip ONLY exact matching command(s) while workspace files, local seeds, \`--git-shim\`, and OS env/toolchain remain unchanged (re-check \`${metafsBin} status ${name} --json\` if anything changed; MetaFS does not fingerprint external env/PATH).`
      );
    }
    const heavyPriors = Array.isArray(trajectory.cost_priors)
      ? trajectory.cost_priors.filter((p) => p && Number(p.max_proc_rss_mb) > 900)
      : [];
    if (heavyPriors.length > 0) {
      const priors = heavyPriors
        .map((p) => `\`${p.cmd_preview}\` (peak_rss=${p.max_proc_rss_mb}MB -> recommend \`--jobs <=${p.recommended_max_jobs}\`)`)
        .join(", ");
      bindingLines.push(`- Workload cost priors: ${priors} (cap \`--jobs\` to avoid OOM/thrashing).`);
    }
  }
  const handoff = mode === "swarm"
    ? `3. Post \`@coordinator [done] ws=${name} snap=<seq/sha> <concise summary + verification results>\` to the board.`
    : `3. Reply directly to the caller with: \`[done] ws=${name} snap=<seq/sha> <concise summary + verification results>\`.`;
  return [
    jailMarker, `You are working in isolated MetaFS workspace \`${name}\` (spawned with \`workspace: "inherit"\` — zero git worktree).`,
    "", "### Workspace Isolation Rules (STRICT)", `- **Your workspace root**: \`${workPath}\``,
    `- **Host repo redline**: NEVER read, search, edit, write, or run mutating commands against \`${hostRoot}\` or \`${hostRoot}/.metafs/\` internals (except your own \`bindings_file\`). Every file path passed to \`read_file\` / \`edit_file\` / \`write_file\` MUST start with \`${workPath}/\`.`,
    `- **No nested \`.git\`**: \`${workPath}\` intentionally has no \`.git\` directory; never run \`git init\`.`,
    `- **File & search tools**: Use built-in read/search/edit tools directly on \`${workPath}/\` (no \`metafs exec\` needed).`, "- **Shell execution**:",
    `  - Compiled builds & heavy test suites (pooled — throttles parallel builds): \`${metafsBin} exec ${name} ${shimFlag} [--lock <name>[:count]] -- <build-or-test-cmd...>\` (auto-bursts to idle host cores when uncontended; pass \`--jobs <N>\` to cap heavy-RSS commands; use \`--lock\` for declared shared resources).`,
    `  - Lightweight read-only shell commands (\`rg\`, \`ls\`, \`head\`, \`git log/status/diff\`), short scripts, outer shells, and dev servers: \`${metafsBin} exec ${name} --no-slot ${shimFlag} -- <cmd...>\` (avoids queueing behind active builds; under \`--git-shim=readonly\`, mutating \`git\` exits 126; never bypass \`SLOT_TIMEOUT\` on heavy builds with \`--no-slot\`).`,
    `- **Inspect state instead of guessing**: Run \`${metafsBin} status ${name} --json\` (or read \`$METAFS_BINDINGS_FILE\`) to verify ports, slots, and dirty files — never run \`lsof | xargs kill -9\`.`,
    ...bindingLines, "- Override any hardcoded repo ports/DB schemas via CLI flags or env vars from bindings/`METAFS_SLOT_*`; never write allocated ports/slots into tracked files.",
    "", "### Ownership", ownerScope, "", "### Done Criteria & Handoff", doneCriteria,
    "1. When finished and verified, snapshot your workspace cleanly:", `   \`${metafsBin} snap ${name} -m "<concise summary>" --json\``,
    `2. Do NOT export, merge, push, or touch \`${hostRoot}\`.`, handoff,
  ].join("\n");
}

// 2. Symlink-Safe Path Resolution, Jail Marker Cache & Structured Path Remap
const JAIL_SYSTEM_MSG_RE = /\[Message\][^\n]*sender=[^\n]*content=\[metafs-jail v1\s+([^\]]+)\]/;
const JAIL_MARKER_RE = /\[metafs-jail v1\s+([^\]]+)\]/;
const SAFE_WS_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const SAFE_NODE_ID_RE = /^[A-Za-z0-9._-]*$/;
const READ_FILE_TOOLS = wordSet("read_file view_file view_file_outline view_code_item list_dir find_by_name grep_search");
const WRITE_FILE_TOOLS = wordSet("edit_file write_file write_to_file replace_file_content multi_replace_file_content delete_file NotebookEdit notebook_edit Edit Write MultiEdit");
const FILE_PATH_KEYS = ["Path", "AbsolutePath", "TargetFile", "DirectoryPath", "SearchDirectory", "SearchPath", "File", "NotebookPath", "path", "file_path", "notebook_path"];
const FILE_PATH_ARRAY_KEYS = ["SearchPaths", "Paths", "paths"];
const SHELL_TOOLS = wordSet("run_command execute_command bash Bash shell exec_command local_shell");
const SHELL_CMD_KEYS = ["CommandLine", "command", "cmd", "script"];
const ALLOWED_METAFS_GLOBAL_SUBCMDS = wordSet("diff show ls refs leases ops");
const ALLOWED_METAFS_WS_SUBCMDS = wordSet("exec snap status env log");
const ALLOWED_METAFS_INFO_FLAGS = wordSet("--version -V --help -h version help");
const FORBIDDEN_METAFS_SUBCMDS = wordSet("rm export restore sys create pin unpin fork try update");
const METAFS_EXEC_VALUE_FLAGS = wordSet("--git-shim --jobs --slot-wait-timeout --lock --lock-wait-timeout");
const METAFS_EXEC_BOOL_FLAGS = wordSet("--no-slot --json --dry-run");
const METAFS_ENV_VALUE_FLAGS = wordSet("--format --jobs --git-shim");
const METAFS_STATUS_VALUE_FLAGS = wordSet("--git-shim");
const METAFS_SNAP_VALUE_FLAGS = wordSet("-m --message");
const METAFS_LOG_VALUE_FLAGS = wordSet("--limit");
const METAFS_COMMON_BOOL_FLAGS = wordSet("--json --dry-run");
const SHELL_BIN_NAMES = wordSet("sh bash zsh");
const SHELL_CONTROL_KEYWORDS = wordSet("then else elif do if while until ! coproc");
const SPECIAL_CMD_BINS = wordSet("git cd pushd metafs eval sh bash zsh");

let activeRealPathCache = null;
function withRealPathCache(fn) {
  if (activeRealPathCache) return fn();
  activeRealPathCache = new Map();
  try { return fn(); } finally { activeRealPathCache = null; }
}

export function resolveRealPathFollowingDangling(rawPath, maxHops = 40) {
  if (typeof rawPath !== "string" || !rawPath) return jailDeny("empty target path (fail-closed) — pass a concrete file path under your workspace `work_path`.");
  if (rawPath.includes("\0")) return jailDeny("NUL byte in target path (fail-closed) — pass a valid UTF-8 path under your workspace `work_path`.");
  const initialResolved = path.resolve(rawPath), hit0 = activeRealPathCache?.get(initialResolved);
  if (hit0?.ok) return hit0;
  let remaining = initialResolved, hops = 0;
  const loopErr = () => jailDeny(`symlink loop detected while resolving \`${fmtSnippet(rawPath)}\` (fail-closed) — use a direct path inside your workspace \`work_path\`.`);
  const cacheDone = (real) => { const out = { ok: true, real }; activeRealPathCache?.set(initialResolved, out); return out; };
  while (true) {
    const parsed = path.parse(remaining), parts = remaining.slice(parsed.root.length).split(path.sep).filter(Boolean);
    let cur = parsed.root || path.sep, restarted = false;
    for (let i = 0; i < parts.length; i += 1) {
      const next = path.join(cur, parts[i]), cached = activeRealPathCache?.get(next);
      if (cached) {
        if (cached.missing) return cacheDone(path.join(cur, ...parts.slice(i)));
        if (cached.symlinkTarget) { if (++hops > maxHops) return loopErr(); remaining = path.resolve(cached.symlinkTarget, ...parts.slice(i + 1)); restarted = true; break; }
        if (cached.ok && cached.real === next) { cur = next; continue; }
      }
      let st;
      try { st = fs.lstatSync(next); }
      catch (err) {
        if (err?.code === "ENOENT" || err?.code === "ENOTDIR") { activeRealPathCache?.set(next, { missing: true }); return cacheDone(path.join(cur, ...parts.slice(i))); }
        return err?.code === "ELOOP" ? loopErr() : jailDeny(`unreadable path \`${fmtSnippet(rawPath)}\` (${err?.code || "error"}, fail-closed) — target an accessible path inside your workspace \`work_path\`.`);
      }
      if (st.isSymbolicLink()) {
        if (++hops > maxHops) return loopErr();
        let target;
        try { target = fs.readlinkSync(next); } catch { return jailDeny(`unreadable symlink \`${fmtSnippet(next)}\` (fail-closed) — use a direct path inside your workspace \`work_path\`.`); }
        if (!target || target.includes("\0")) return jailDeny(`invalid symlink target at \`${fmtSnippet(next)}\` (fail-closed) — use a direct path inside your workspace \`work_path\`.`);
        const resolvedLink = path.isAbsolute(target) ? path.resolve(target) : path.resolve(cur, target);
        activeRealPathCache?.set(next, { symlinkTarget: resolvedLink });
        remaining = path.resolve(resolvedLink, ...parts.slice(i + 1)); restarted = true; break;
      }
      activeRealPathCache?.set(next, { ok: true, real: next }); cur = next;
    }
    if (!restarted) return cacheDone(cur);
  }
}

const safeRealOrResolved = (p) => { const r = resolveRealPathFollowingDangling(p); return r.ok ? r.real : path.resolve(p); };

function findEnclosingNodeWorkMetaDir(startPath) {
  for (let walk = startPath, parent; ; walk = parent) {
    const nodeDir = path.dirname(walk), nodesDir = path.dirname(nodeDir), metafsDir = path.dirname(nodesDir), nodeId = path.basename(nodeDir);
    if (path.basename(walk) === "work" && nodeId && nodeId !== "." && nodeId !== ".." && path.basename(nodesDir) === "nodes" && path.basename(metafsDir) === ".metafs") return metafsDir;
    if ((parent = path.dirname(walk)) === walk) return null;
  }
}

export function findHostRepoRootFromWorkspace(startDir, bindingsFile = process.env.METAFS_BINDINGS_FILE || "") {
  if (typeof bindingsFile === "string" && bindingsFile.trim()) {
    const runtimeDir = path.dirname(path.dirname(safeRealOrResolved(bindingsFile.trim()))), metafsDir = path.dirname(runtimeDir);
    if (path.basename(runtimeDir) === "runtime" && path.basename(metafsDir) === ".metafs") return path.dirname(metafsDir);
  }
  if (!startDir) return null;
  let cur = safeRealOrResolved(path.resolve(startDir));
  try { if (fs.existsSync(cur) && !fs.statSync(cur).isDirectory()) cur = path.dirname(cur); } catch { /* keep */ }
  const metafsDir = findEnclosingNodeWorkMetaDir(cur);
  return metafsDir ? path.dirname(metafsDir) : findGitRoot(cur);
}

export function inferWorkspaceFromCwd(cwd) {
  if (!cwd) return null;
  const res = resolveRealPathFollowingDangling(path.resolve(cwd));
  if (!res.ok) return null;
  const metafsDir = findEnclosingNodeWorkMetaDir(res.real);
  if (!metafsDir || !pathExistsSafe(path.join(metafsDir, "state.db"))) return null;
  let workReal = res.real;
  while (path.dirname(path.dirname(path.dirname(workReal))) !== metafsDir) {
    const parent = path.dirname(workReal);
    if (parent === workReal) return null;
    workReal = parent;
  }
  const hostRoot = path.dirname(metafsDir), nodeId = path.basename(path.dirname(workReal));
  return { hostRoot, nodeId, ownWorkLex: path.join(hostRoot, ".metafs", "nodes", nodeId, "work"), ownWorkReal: workReal };
}

function findLexicalHostRoots(startDir, bindingsFile = process.env.METAFS_BINDINGS_FILE || "") {
  const out = [];
  if (typeof bindingsFile === "string" && bindingsFile.trim()) {
    const runtimeDir = path.dirname(path.dirname(path.resolve(bindingsFile.trim()))), metafsDir = path.dirname(runtimeDir);
    if (path.basename(runtimeDir) === "runtime" && path.basename(metafsDir) === ".metafs") out.push(path.dirname(metafsDir));
  }
  if (startDir) {
    const metafsDir = findEnclosingNodeWorkMetaDir(path.resolve(startDir));
    if (metafsDir) out.push(path.dirname(metafsDir));
    const gitLex = findGitRoot(startDir);
    if (gitLex) out.push(gitLex);
  }
  return [...new Set(out)];
}

const isMetafsDbFile = (p) => {
  const b = path.basename(p);
  return b === "state.db" || b.startsWith("state.db-") || b === "resources.db" || b.startsWith("resources.db-");
};
const isProtectedHomeDb = (lexAbs, realAbs, roots) =>
  (isInsideResolved(lexAbs, roots.metafsHome) || isInsideResolved(realAbs, roots.metafsHomeReal)) &&
  (isMetafsDbFile(lexAbs) || isMetafsDbFile(realAbs));

function computeJailRoots(jail, { baseDir = "", bindingsFile = "" } = {}) {
  const hostRoot = path.resolve(jail.host), workRoot = path.resolve(jail.work);
  const hostReal = safeRealOrResolved(hostRoot), workReal = safeRealOrResolved(workRoot);
  const hostMetafsRoot = path.join(hostRoot, ".metafs"), hostMetafsReal = safeRealOrResolved(hostMetafsRoot);
  const homeDir = process.env.HOME || os.homedir();
  const metafsHome = path.resolve(process.env.METAFS_HOME || path.join(homeDir || os.homedir(), ".metafs"));
  let nodesDirReal = null, runtimeOwnRoot = null, runtimeOwnReal = null;
  for (const [wPath, isReal] of [[workRoot, false], [workReal, true]]) {
    const nodeDir = path.dirname(wPath), maybeNodes = path.dirname(nodeDir), nodeSeg = jail.node || path.basename(nodeDir);
    if (path.basename(wPath) !== "work" || path.basename(maybeNodes) !== "nodes") continue;
    if (isReal) nodesDirReal = maybeNodes;
    if (nodeSeg && SAFE_NODE_ID_RE.test(nodeSeg) && !nodeSeg.includes("..")) {
      const rt = path.join(path.dirname(maybeNodes), "runtime", nodeSeg);
      if (isReal) runtimeOwnReal = rt; else runtimeOwnRoot = rt;
    }
  }
  if (jail.node && SAFE_NODE_ID_RE.test(jail.node) && !jail.node.includes("..")) {
    if (!runtimeOwnRoot) runtimeOwnRoot = path.join(hostMetafsRoot, "runtime", jail.node);
    if (!runtimeOwnReal) runtimeOwnReal = path.join(hostMetafsReal, "runtime", jail.node);
  }
  const extraHostRoots = [...new Set([hostRoot, hostReal, ...findLexicalHostRoots(baseDir, bindingsFile)].map((p) => path.resolve(p)))];
  const hasCustomWork = Boolean(process.env.METAFS_NODE_ID && process.env.METAFS_WORK_DIR?.trim());
  const extraWorkRoots = [...new Set([
    workRoot, workReal,
    ...(!hasCustomWork && jail.node ? extraHostRoots.map((h) => path.join(h, ".metafs", "nodes", jail.node, "work")) : []),
  ].filter(Boolean))];
  const extraRuntimeRoots = [runtimeOwnRoot, runtimeOwnReal, ...(jail.node ? extraHostRoots.map((h) => path.join(h, ".metafs", "runtime", jail.node)) : [])];
  if (typeof bindingsFile === "string" && bindingsFile.trim()) {
    const bfDir = path.dirname(path.resolve(bindingsFile.trim()));
    extraRuntimeRoots.push(bfDir, safeRealOrResolved(bfDir));
  }
  return {
    hostRoot, hostReal, workRoot, workReal, hostGitRoot: path.join(hostRoot, ".git"), hostGitReal: path.join(hostReal, ".git"),
    hostMetafsRoot, hostMetafsReal, homeDir: homeDir ? path.resolve(homeDir) : "", homeReal: homeDir ? safeRealOrResolved(homeDir) : "",
    metafsHome, metafsHomeReal: safeRealOrResolved(metafsHome), nodesDirReal, runtimeOwnRoot, runtimeOwnReal,
    extraHostRoots, extraWorkRoots, extraRuntimeRoots: [...new Set(extraRuntimeRoots.filter(Boolean))],
  };
}

export function parseJailMarker(text) {
  const match = typeof text === "string" && text ? text.match(JAIL_MARKER_RE) : null;
  if (!match) return null;
  const kv = {}, tokens = match[1].trim().split(/\s+/).filter(Boolean);
  if (!tokens.length) return null;
  for (const t of tokens) { const eq = t.indexOf("="); if (eq <= 0) return null; kv[t.slice(0, eq)] = t.slice(eq + 1); }
  const { ws = "", node = "", shim = "" } = kv;
  if (!ws || !SAFE_WS_NAME_RE.test(ws) || ws.includes("..") || !SAFE_NODE_ID_RE.test(node) || node.includes("..")) return null;
  if ((shim !== "readonly" && shim !== "off") || typeof kv.host !== "string" || typeof kv.work !== "string") return null;
  try {
    const host = decodeURIComponent(kv.host), work = decodeURIComponent(kv.work);
    return path.isAbsolute(host) && path.isAbsolute(work) && !host.includes("\0") && !work.includes("\0")
      ? { ws, node, shim, host: path.resolve(host), work: path.resolve(work) } : null;
  } catch { return null; }
}
export const extractJailMarker = parseJailMarker;

function writeJailCache(cachePath, record) {
  if (!cachePath) return;
  try {
    const dir = path.dirname(cachePath), tmp = `${cachePath}.${process.pid}.tmp`;
    fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(tmp, JSON.stringify(record), "utf8"); fs.renameSync(tmp, cachePath);
    const entries = fs.readdirSync(dir);
    if (entries.length > 32) {
      const cutoff = Date.now() - 86400000;
      for (const n of entries) if (n.endsWith(".json") || n.endsWith(".tmp")) try { const f = path.join(dir, n); if (fs.statSync(f).mtimeMs < cutoff) fs.unlinkSync(f); } catch { /* ignore */ }
    }
  } catch { /* best effort */ }
}

export function resolveConversationJail(conversationId, transcriptPath) {
  const safeId = String(conversationId || "").replace(/[^A-Za-z0-9_-]/g, "");
  const cacheDir = process.env.METAFS_JAIL_CACHE_DIR || (process.env.PLUGIN_DATA ? path.join(process.env.PLUGIN_DATA, "jail-cache") : path.join(os.tmpdir(), "metafs-jail-cache"));
  const cachePath = safeId ? path.join(cacheDir, `${safeId}.json`) : null;
  if (cachePath && pathExistsSafe(cachePath)) {
    try {
      const cached = JSON.parse(fs.readFileSync(cachePath, "utf8"));
      if (cached?.jailed === true) return cached.invalid ? cached : { ...cached, missingWork: !pathExistsSafe(cached.work) };
      if (cached?.jailed === false) return null;
    } catch { /* re-scan */ }
  }
  if (typeof transcriptPath !== "string" || !transcriptPath) return null;
  let lines = null, fd;
  try {
    fd = fs.openSync(transcriptPath, "r");
    const size = Math.min(512 * 1024, Math.max(4096, fs.fstatSync(fd).size)), buf = Buffer.allocUnsafe(size), n = fs.readSync(fd, buf, 0, size, 0);
    lines = n <= 0 ? [] : buf.subarray(0, n).toString("utf8").split(/\r?\n/).filter(Boolean).slice(0, 64);
  } catch { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch { /* ignore */ } }

  for (const line of lines) {
    const obj = parseJsonSafe(line);
    if (!obj || typeof obj !== "object") continue;
    if (obj.source === "USER" || obj.source === "MODEL") { writeJailCache(cachePath, { jailed: false }); return null; }
    const m = obj.source === "SYSTEM" && obj.type === "SYSTEM_MESSAGE" && typeof obj.content === "string" ? obj.content.match(JAIL_SYSTEM_MSG_RE) : null;
    if (!m) continue;
    const jail = parseJailMarker(`[metafs-jail v1 ${m[1]}]`);
    const rec = jail ? { jailed: true, ...jail } : { jailed: true, invalid: true, reason: "MetaFS jail: malformed `[metafs-jail v1 ...]` birth marker (fail-closed) — re-provision workspace via `metafs_prepare_worker`." };
    writeJailCache(cachePath, rec);
    return jail ? { ...rec, missingWork: !pathExistsSafe(jail.work) } : rec;
  }
  return null;
}

function evaluatePath(raw, jail, roots, { writeMode = false, baseDir = roots.hostRoot, remapHost = true, blockExternalWrites = true, toolLabel = "write" } = {}) {
  if (typeof raw !== "string" || !raw) return writeMode ? jailDeny(`empty write target path (fail-closed) — pass a path under \`${roots.workRoot}/\`.`) : { unchanged: true };
  if (raw.includes("\0")) return jailDeny(`NUL byte in path (fail-closed) — pass a valid UTF-8 path under \`${roots.workRoot}/\`.`);
  const lexicalCand = path.isAbsolute(raw) ? path.resolve(raw) : path.resolve(baseDir, raw);
  if (isInsideResolved(lexicalCand, roots.hostGitRoot) || roots.extraHostRoots.some((h) => isInsideResolved(lexicalCand, path.join(h, ".git")))) {
    return jailDeny(`blocked direct access to host \`.git\` path \`${fmtSnippet(raw)}\` — use \`run_command\` (\`git status\`/\`git diff\`/\`git log\`) or \`metafs diff ${jail.ws}@base..${jail.ws}\` instead.`);
  }
  const candRealRes = resolveRealPathFollowingDangling(lexicalCand);
  if (!candRealRes.ok) return { deny: candRealRes.deny };
  const candReal = candRealRes.real;
  if (isInsideResolved(candReal, roots.hostGitReal)) return jailDeny(`path \`${fmtSnippet(raw)}\` resolves into host \`.git\` (\`${fmtSnippet(candReal)}\`) — use \`run_command\` (\`git status\`/\`git diff\`/\`git log\`) instead.`);
  const inWorkLex = isInsideResolved(lexicalCand, roots.workRoot) || roots.extraWorkRoots.some((w) => isInsideResolved(lexicalCand, w));
  const inWorkReal = isInsideResolved(candReal, roots.workReal);
  const inHostMetafsLex = isInsideResolved(lexicalCand, roots.hostMetafsRoot) || roots.extraHostRoots.some((h) => isInsideResolved(lexicalCand, path.join(h, ".metafs")));
  if (inWorkLex) {
    return inWorkReal ? { unchanged: true, effective: lexicalCand }
      : jailDeny(`symlink \`${fmtSnippet(raw)}\` resolves to \`${fmtSnippet(candReal)}\` outside workspace \`${roots.workRoot}\` — operate directly on files inside \`${roots.workRoot}/\`.`);
  }
  if (inWorkReal && !inHostMetafsLex) return { unchanged: true, effective: lexicalCand };
  if (isProtectedHomeDb(lexicalCand, candReal, roots)) {
    return jailDeny(`blocked ${writeMode ? `\`${toolLabel}\` on` : "direct read of"} MetaFS database \`${fmtSnippet(raw)}\` — query workspace state via \`metafs status ${jail.ws} --json\` instead.`);
  }
  const inRuntimeLex = roots.extraRuntimeRoots.some((rt) => isInsideResolved(lexicalCand, rt));
  const inRuntimeReal = Boolean(roots.runtimeOwnReal && isInsideResolved(candReal, roots.runtimeOwnReal));
  if (inRuntimeLex || inRuntimeReal) {
    if (writeMode) return jailDeny(`blocked write to read-only runtime bindings path \`${fmtSnippet(raw)}\` — \`bindings.json\` is read-only (\`0444\`); write files inside \`${roots.workRoot}/\` instead.`);
    if (roots.runtimeOwnReal && !inRuntimeReal) return jailDeny(`symlink \`${fmtSnippet(raw)}\` resolves outside workspace runtime directory — read \`bindings.json\` directly without symlinks.`);
    return { unchanged: true, effective: lexicalCand };
  }
  if (inHostMetafsLex || isInsideResolved(candReal, roots.hostMetafsReal)) {
    return jailDeny(`blocked direct access to MetaFS internal path \`${fmtSnippet(raw)}\` — inspect state via \`metafs status ${jail.ws} --json\` and keep file operations under \`${roots.workRoot}/\`.`);
  }
  const matchedLexHost = roots.extraHostRoots.find((h) => isInsideResolved(lexicalCand, h));
  if (matchedLexHost || isInsideResolved(candReal, roots.hostReal)) {
    const rel = matchedLexHost ? path.relative(matchedLexHost, lexicalCand) : path.relative(roots.hostReal, candReal);
    const remapped = path.join(roots.workRoot, rel);
    if (!remapHost) {
      return { deny: `MetaFS workspace guardrail: blocked \`${toolLabel}\` on host path \`${fmtSnippet(raw)}\` outside your assigned workspace (${jail.ws}) — edit \`${remapped}\` instead.` };
    }
    const remReal = resolveRealPathFollowingDangling(remapped);
    if (!remReal.ok) return { deny: remReal.deny };
    return isInsideResolved(remReal.real, roots.workReal) ? { remapped, effective: remapped }
      : jailDeny(`remapped path \`${fmtSnippet(remapped)}\` resolves via symlink to \`${fmtSnippet(remReal.real)}\` outside \`${roots.workRoot}\` — edit files inside \`${roots.workRoot}/\` without escaping symlinks.`);
  }
  if (writeMode) {
    return blockExternalWrites
      ? jailDeny(`blocked write to external path \`${fmtSnippet(raw)}\` outside workspace \`${roots.workRoot}\` — write all project and temporary files inside \`${roots.workRoot}/\`.`)
      : { unchanged: true, effective: lexicalCand };
  }
  if (roots.nodesDirReal && isInsideResolved(candReal, roots.nodesDirReal) && !inWorkReal) {
    return jailDeny(`blocked read of sibling workspace path \`${fmtSnippet(raw)}\` — stay strictly inside your assigned workspace \`${roots.workRoot}/\`.`);
  }
  return { unchanged: true, effective: lexicalCand };
}

function remapAgyFastPath(raw, jail, roots, rawCwd, effectiveCwd, writeMode) {
  if (typeof raw !== "string" || !raw) return writeMode ? jailDeny(`empty \`agy-fast\` path (fail-closed) — pass a path inside \`${roots.workRoot}/\`.`) : { unchanged: true };
  if (raw.includes("\0")) return jailDeny(`NUL byte in \`agy-fast\` path (fail-closed) — pass a valid path inside \`${roots.workRoot}/\`.`);
  if (!path.isAbsolute(raw)) {
    const effResolved = path.resolve(effectiveCwd, raw);
    if (isInsideResolved(path.resolve(rawCwd, raw), roots.hostGitRoot) || isInsideResolved(effResolved, roots.hostGitRoot)) return jailDeny(`blocked \`agy-fast\` access to host \`.git\` via \`${fmtSnippet(raw)}\` — run read-only \`git\` via \`run_command\` instead.`);
    if (writeMode && !isInsideResolved(effResolved, roots.workRoot)) return jailDeny(`relative \`agy-fast\` write path \`${fmtSnippet(raw)}\` escapes \`${roots.workRoot}\` — keep edit paths inside \`${roots.workRoot}/\`.`);
  }
  return evaluatePath(raw, jail, roots, { writeMode, baseDir: effectiveCwd });
}

// 3. Compact Single-Pass Shell Tokenizer (~175 lines: quotes, comments, heredocs, redirs)
const mayNeedTokenPathScan = (val) => {
  const c0 = val.charCodeAt(0);
  return c0 === 47 || (val.length > 2 && c0 === 45 && val.charCodeAt(2) === 47) ||
    val.includes("..") || val.includes("~") || val.includes("$") || val.includes("=/") || val.includes(":/") || val.includes(".metafs") || val.includes("ro-gitdir") || val.includes("metafs-jail-cache");
};

function consumeHeredocBodies(src, cursor, pending, onBody = null) {
  for (const h of pending) {
    const bodyStart = cursor;
    let found = false;
    while (cursor <= src.length) {
      const nl = src.indexOf("\n", cursor), lineEnd = nl >= 0 ? nl : src.length;
      const rawLine = src.slice(cursor, lineEnd), cleanLine = rawLine.endsWith("\r") ? rawLine.slice(0, -1) : rawLine;
      if ((h.stripTabs ? cleanLine.replace(/^\t+/, "") : cleanLine) === h.delim) {
        if (onBody && !onBody(h, src.slice(bodyStart, cursor))) return -1;
        cursor = nl >= 0 ? lineEnd + 1 : src.length; found = true; break;
      }
      if (nl < 0) break;
      cursor = lineEnd + 1;
    }
    if (!found) return -1;
  }
  pending.length = 0;
  return cursor;
}

function scanBacktickSubst(src, openTickIdx) {
  let inner = "";
  for (let i = openTickIdx + 1; i < src.length; i += 1) {
    const ch = src[i];
    if (ch === "\\" && i + 1 < src.length) { const nx = src[++i]; if (nx === "\\" || nx === "`" || nx === "$") inner += nx; else if (nx !== "\n") inner += `\\${nx}`; }
    else if (ch === "`") return { ok: true, inner, raw: src.slice(openTickIdx, i + 1), endIdx: i };
    else inner += ch;
  }
  return { ok: false };
}

function scanBalancedDelimiter(src, openIdx, openCh, closeCh) {
  let depth = 1, quote = null, ansiC = false, arithMinDepth = openCh === "(" && src[openIdx + 1] === "(" ? 1 : 0;
  const subs = [], pendingHeredocs = [];
  for (let i = openIdx + 1; i < src.length; i += 1) {
    const ch = src[i];
    if (quote) {
      if ((quote === '"' || ansiC) && ch === "\\" && i + 1 < src.length) i += 1;
      else if (quote === '"' && (ch === "`" || (ch === "$" && src[i + 1] === "("))) {
        const sub = ch === "`" ? scanBacktickSubst(src, i) : scanBalancedDelimiter(src, i + 1, "(", ")");
        if (!sub.ok) return { ok: false };
        if (openCh === "{") subs.push(sub.inner);
        i = sub.endIdx;
      } else if (ch === quote) quote = null;
      continue;
    }
    if (openCh === "(" && (ch === "\n" || ch === "\r") && pendingHeredocs.length) {
      const nextPos = consumeHeredocBodies(src, ch === "\r" && src[i + 1] === "\n" ? i + 2 : i + 1, pendingHeredocs);
      if (nextPos < 0) return { ok: false };
      i = nextPos - 1; continue;
    }
    if (ch === "\\" && i + 1 < src.length) i += 1;
    else if ((ch === "$" && (src[i + 1] === "'" || src[i + 1] === '"')) || ch === "'" || ch === '"') { quote = ch === "$" ? src[++i] : ch; ansiC = ch === "$" && quote === "'"; }
    else if ((ch === "$" && src[i + 1] === "(") || ch === "`") {
      const sub = ch === "`" ? scanBacktickSubst(src, i) : scanBalancedDelimiter(src, i + 1, "(", ")");
      if (!sub.ok) return { ok: false };
      if (openCh === "{") subs.push(sub.inner);
      i = sub.endIdx;
    } else if (openCh === "(" && !arithMinDepth && ch === "<" && src[i + 1] === "<" && src[i + 2] !== "<") {
      const hm = src.slice(i + 2).match(/^(-|~)?[ \t]*(?:'([^'\r\n]+)'|"([^"\r\n]+)"|\\?([A-Za-z0-9_.-]+))/);
      if (hm) { pendingHeredocs.push({ delim: hm[2] ?? hm[3] ?? hm[4], stripTabs: hm[1] === "-" }); i += 1 + hm[0].length; } else i += 1;
    } else if (openCh === "(" && ch === "#" && (i === openIdx + 1 || /[\s;&|(\r\n]/.test(src[i - 1]))) {
      while (i + 1 < src.length && src[i + 1] !== "\n" && src[i + 1] !== "\r") i += 1;
    } else if (openCh === "(" && !arithMinDepth && ch === "(" && src[i + 1] === "(") { arithMinDepth = depth + 1; depth += 2; i += 1; }
    else if (ch === openCh) depth += 1;
    else if (ch === closeCh && --depth >= 0) {
      if (arithMinDepth && depth < arithMinDepth) arithMinDepth = 0;
      if (!depth) return pendingHeredocs.length ? { ok: false } : { ok: true, inner: src.slice(openIdx + 1, i), raw: src.slice(openIdx - 1, i + 1), subs, endIdx: i };
    }
  }
  return { ok: false };
}

function scanDollarOrBacktick(src, idx) {
  if (src[idx] === "$" && (src[idx + 1] === "(" || src[idx + 1] === "{")) {
    const isParen = src[idx + 1] === "(", res = scanBalancedDelimiter(src, idx + 1, isParen ? "(" : "{", isParen ? ")" : "}");
    return res.ok ? { ok: true, text: res.raw, subs: isParen ? [res.inner] : res.subs, hasVar: !isParen, endIdx: res.endIdx }
      : { ok: false, error: isParen ? "unclosed command substitution" : "unclosed brace expansion" };
  }
  if (src[idx] === "$") return { ok: true, text: "$", subs: [], hasVar: Boolean(src[idx + 1] && /[A-Za-z0-9_@*#?$!-]/.test(src[idx + 1])), endIdx: idx };
  const bt = scanBacktickSubst(src, idx);
  return bt.ok ? { ok: true, text: bt.raw, subs: [bt.inner], hasVar: false, endIdx: bt.endIdx } : { ok: false, error: "unclosed backtick" };
}

let lastLexInput = null, lastLexOutput = null;

export function lexShellCommand(rawCmd) {
  if (typeof rawCmd !== "string") return { ok: false, error: "non-string command" };
  if (rawCmd === lastLexInput) return lastLexOutput;
  if (rawCmd.includes("\0")) return { ok: false, fatal: true, error: "NUL byte in shell command" };
  const segments = [], allSubstitutions = [], pendingHeredocs = [], liveGroups = [];
  let segStart = 0, opBefore = null, pendingRedir = null, quote = null, ansiC = false, lexHasSpecialCmd = false;
  let words = [], tokens = [], redirs = [], segSubs = [], segHeredocs = [], groupOpens = [], groupCloses = [];
  let segHasSpecialCmd = false, segAnyWordNeedsScan = false;
  let inWord = false, val = "", noSubVal = "", rawStart = -1, quoted = false, hasVarExpansion = false, hasCmdSubst = false, wordSubs = [];

  const resetWord = () => { inWord = false; val = ""; noSubVal = ""; rawStart = -1; quoted = false; hasVarExpansion = false; hasCmdSubst = false; wordSubs = []; };
  const appendLit = (s) => { val += s; noSubVal += s; };
  const consumeExpansion = (idx) => {
    const exp = scanDollarOrBacktick(rawCmd, idx);
    if (exp.ok) {
      val += exp.text; noSubVal += exp.subs.length ? "__SUB__" : exp.text;
      if (exp.hasVar) hasVarExpansion = true;
      if (exp.subs.length) { hasCmdSubst = true; wordSubs.push(...exp.subs); allSubstitutions.push(...exp.subs); }
    }
    return exp;
  };
  const flushWord = (endIdx) => {
    if (!inWord) return;
    const wordStart = rawStart, rawSlice = rawCmd.slice(wordStart, endIdx), curSubs = wordSubs;
    const hasExpansion = hasVarExpansion || hasCmdSubst, needsScan = hasExpansion || mayNeedTokenPathScan(val);
    const word = { value: val, noSub: hasCmdSubst ? noSubVal : val, raw: rawSlice, quoted, hasVarExpansion, hasCmdSubst, hasExpansion, needsScan };
    resetWord();
    if (pendingRedir) {
      if (curSubs.length) segSubs.push(...curSubs);
      const redir = { op: pendingRedir.op, fd: pendingRedir.fd, target: word, isFdDup: false, dangling: false, afterCloses: groupCloses.length };
      redirs.push(redir);
      if (pendingRedir.op === "<<" || pendingRedir.op === "<<-") segHeredocs.push({ redir, delim: word.value, stripTabs: pendingRedir.op === "<<-", expandBody: !word.quoted && !rawSlice.includes("\\"), ownerSeg: null });
      pendingRedir = null; return;
    }
    if (groupCloses.length) { flushSegment(wordStart, ";"); segStart = wordStart; }
    if (curSubs.length) segSubs.push(...curSubs);
    if (needsScan) segAnyWordNeedsScan = true;
    if (SPECIAL_CMD_BINS.has(baseName(word.value))) { segHasSpecialCmd = true; lexHasSpecialCmd = true; }
    words.push(word); tokens.push(word.value);
  };
  const flushSegment = (endIdx, nextOp) => {
    flushWord(endIdx);
    if (pendingRedir) { redirs.push({ op: pendingRedir.op, fd: pendingRedir.fd, target: null, isFdDup: false, dangling: true, afterCloses: groupCloses.length }); pendingRedir = null; }
    if (words.length || redirs.length || groupOpens.length || groupCloses.length) {
      if (segments.length && segments[segments.length - 1].opAfter === null) segments[segments.length - 1].opAfter = opBefore;
      const segObj = { raw: rawCmd.slice(segStart, endIdx), opBefore, opAfter: nextOp, groupOpens, groupCloses, words, tokens, redirs, substitutions: segSubs, hasSpecialCmd: segHasSpecialCmd, anyWordNeedsScan: segAnyWordNeedsScan };
      segments.push(segObj);
      for (const h of segHeredocs) { h.ownerSeg = segObj; pendingHeredocs.push(h); }
    } else if (segments.length && nextOp !== null) segments[segments.length - 1].opAfter = nextOp;
    opBefore = nextOp; words = []; tokens = []; redirs = []; segSubs = []; segHeredocs = []; groupOpens = []; groupCloses = [];
    segHasSpecialCmd = false; segAnyWordNeedsScan = false;
  };

  for (let i = 0; i < rawCmd.length; i += 1) {
    const ch = rawCmd[i];
    if (quote) {
      if (quote === "'" && !ansiC) {
        const closeIdx = rawCmd.indexOf("'", i);
        if (closeIdx < 0) return { ok: false, error: "unclosed quote" };
        if (closeIdx > i) appendLit(rawCmd.slice(i, closeIdx));
        i = closeIdx; quote = null;
      } else if (quote === "'" && ansiC) {
        if (ch === "\\" && i + 1 < rawCmd.length) appendLit(rawCmd[++i]); else if (ch === "'") { quote = null; ansiC = false; } else appendLit(ch);
      } else if (ch === "\\" && i + 1 < rawCmd.length) {
        const nx = rawCmd[++i];
        if (nx !== "\n") appendLit(nx === '"' || nx === "\\" || nx === "$" || nx === "`" ? nx : `\\${nx}`);
      } else if (ch === '"') quote = null;
      else if (ch === "$" || ch === "`") { const exp = consumeExpansion(i); if (!exp.ok) return { ok: false, error: exp.error }; i = exp.endIdx; }
      else {
        let j = i + 1;
        while (j < rawCmd.length) { const c2 = rawCmd.charCodeAt(j); if (c2 === 34 || c2 === 92 || c2 === 36 || c2 === 96) break; j += 1; }
        appendLit(rawCmd.slice(i, j)); i = j - 1;
      }
      continue;
    }
    if (ch === "\\" && rawCmd[i + 1] === "\n") { i += 1; continue; }
    if (ch === "\\") { if (i + 1 >= rawCmd.length) return { ok: false, error: "trailing backslash" }; if (!inWord) { inWord = true; rawStart = i; } appendLit(rawCmd[++i]); continue; }
    if (ch === "#" && !inWord) { while (i + 1 < rawCmd.length && rawCmd[i + 1] !== "\n" && rawCmd[i + 1] !== "\r") i += 1; continue; }
    if (ch === "\n" || ch === "\r") {
      flushSegment(i, "\n");
      if (pendingHeredocs.length) {
        let hdErr = null;
        const nextCursor = consumeHeredocBodies(rawCmd, ch === "\r" && rawCmd[i + 1] === "\n" ? i + 2 : i + 1, pendingHeredocs, (h, body) => {
          h.redir.heredocBody = body; h.redir.heredocQuoted = !h.expandBody;
          if (!h.expandBody || (!body.includes("$") && !body.includes("`"))) return true;
          for (let b = 0; b < body.length; b += 1) {
            if (body[b] === "\\" && b + 1 < body.length) b += 1;
            else if (body[b] === "$" || body[b] === "`") {
              const exp = scanDollarOrBacktick(body, b);
              if (!exp.ok) { hdErr = exp.error; return false; }
              if (exp.subs.length) { h.ownerSeg.substitutions.push(...exp.subs); allSubstitutions.push(...exp.subs); }
              b = exp.endIdx;
            }
          }
          return true;
        });
        if (nextCursor < 0) return { ok: false, error: hdErr || "unclosed heredoc" };
        i = nextCursor - 1; segStart = nextCursor; continue;
      }
      while (rawCmd[i + 1] === "\n" || rawCmd[i + 1] === "\r") i += 1;
      segStart = i + 1; continue;
    }
    const cc = rawCmd.charCodeAt(i);
    if (cc === 32 || cc === 9 || cc === 11 || cc === 12) { flushWord(i); continue; }
    if ((ch === "$" && (rawCmd[i + 1] === "'" || rawCmd[i + 1] === '"')) || ch === "'" || ch === '"') {
      if (!inWord) { inWord = true; rawStart = i; }
      quoted = true; quote = ch === "$" ? rawCmd[++i] : ch; ansiC = ch === "$" && quote === "'"; continue;
    }
    if (ch === "$" || ch === "`") {
      if (!inWord) { inWord = true; rawStart = i; }
      const exp = consumeExpansion(i);
      if (!exp.ok) return { ok: false, error: exp.error };
      i = exp.endIdx; continue;
    }
    if (ch === "&" && rawCmd[i + 1] === ">") { flushWord(i); const isApp = rawCmd[i + 2] === ">"; pendingRedir = { op: isApp ? "&>>" : "&>", fd: "&" }; i += isApp ? 2 : 1; continue; }
    if (ch === "&" || ch === "|" || ch === ";") {
      const nx = rawCmd[i + 1], op = ch === "&" ? (nx === "&" ? "&&" : "&") : ch === "|" ? (nx === "|" ? "||" : nx === "&" ? "|&" : "|") : nx === ";" ? ";;" : ";";
      flushSegment(i, op); if (op.length === 2) i += 1; segStart = i + 1; continue;
    }
    if (ch === ">" || ch === "<") {
      let fd = "";
      if (inWord && !quoted && !hasVarExpansion && !hasCmdSubst && /^[0-9]+$/.test(val)) { fd = val; resetWord(); } else flushWord(i);
      let op = ch;
      if (ch === ">" && /[>&|]/.test(rawCmd[i + 1] || "")) op = ch + rawCmd[++i];
      else if (ch === "<" && rawCmd[i + 1] === "<") op = rawCmd[i + 2] === "<" || rawCmd[i + 2] === "-" ? ((i += 2), `<<${rawCmd[i]}`) : ((i += 1), "<<");
      else if (ch === "<" && /[&>]/.test(rawCmd[i + 1] || "")) op = ch + rawCmd[++i];
      if ((op === ">&" || op === "<&") && /[0-9-]/.test(rawCmd[i + 1] || "")) {
        let j = i + 1; while (j < rawCmd.length && /[0-9-]/.test(rawCmd[j])) j += 1;
        const dup = rawCmd.slice(i + 1, j);
        redirs.push({ op, fd, target: { value: dup, noSub: dup, raw: dup, quoted: false, hasVarExpansion: false, hasCmdSubst: false, hasExpansion: false, needsScan: false }, isFdDup: true, dangling: false, afterCloses: groupCloses.length });
        i = j - 1; continue;
      }
      pendingRedir = { op, fd }; continue;
    }
    if (ch === "(") {
      if (inWord && rawCmd[i + 1] === ")") { flushWord(i); i += 1; flushSegment(i, "()"); segStart = i + 1; continue; }
      if (inWord || words.length || redirs.length || groupCloses.length || pendingRedir) { flushSegment(i, "("); segStart = i + 1; }
      groupOpens.push("("); liveGroups.push("("); continue;
    }
    if (ch === ")") {
      flushWord(i); const pIdx = liveGroups.lastIndexOf("(");
      if (pIdx >= 0) while (liveGroups.length > pIdx) groupCloses.push(liveGroups.pop()); else { flushSegment(i, ")"); segStart = i + 1; }
      continue;
    }
    if (!inWord && !pendingRedir && ch === "{" && (i + 1 >= rawCmd.length || /\s/.test(rawCmd[i + 1])) &&
        (groupCloses.length || (!redirs.length && words.every((w) => !w.quoted && (SHELL_CONTROL_KEYWORDS.has(w.value) || w.value === "time"))))) {
      if (groupCloses.length) { flushSegment(i, ";"); segStart = i + 1; }
      groupOpens.push("{"); liveGroups.push("{"); continue;
    }
    if (!inWord && !pendingRedir && ((!words.length && !redirs.length) || groupCloses.length) &&
        ch === "}" && liveGroups[liveGroups.length - 1] === "{" && (i + 1 >= rawCmd.length || /[\s;&|)<>}\r\n]/.test(rawCmd[i + 1]))) {
      groupCloses.push(liveGroups.pop()); continue;
    }
    if (!inWord) { inWord = true; rawStart = i; if (ch === "~") hasVarExpansion = true; }
    else if (ch === "~" && (val.endsWith("=") || val.endsWith(":"))) hasVarExpansion = true;
    let j = i + 1;
    while (j < rawCmd.length) {
      const c2 = rawCmd.charCodeAt(j);
      if (c2 <= 32 || c2 === 34 || c2 === 36 || c2 === 38 || c2 === 39 || c2 === 40 || c2 === 41 || c2 === 59 || c2 === 60 || c2 === 62 || c2 === 92 || c2 === 96 || c2 === 124 || c2 === 125 || c2 === 126) break;
      j += 1;
    }
    appendLit(j === i + 1 ? ch : rawCmd.slice(i, j)); i = j - 1;
  }
  if (quote !== null) return { ok: false, error: "unclosed quote" };
  flushSegment(rawCmd.length, null);
  if (pendingHeredocs.length) return { ok: false, error: "unclosed heredoc" };
  const result = { ok: true, segments, substitutions: allSubstitutions, hasSpecialCmd: lexHasSpecialCmd };
  if (rawCmd.length <= 65536) { lastLexInput = rawCmd; lastLexOutput = result; }
  return result;
}

// 4. Shared Command Wrapper, Git & Env/Tilde Helpers
const WRAPPER_BINS = wordSet("env command exec nohup time nice timeout stdbuf ionice caffeinate builtin");
const WRAPPER_VAL_FLAGS = wordSet("-u -C -S --unset --chdir --split-string -a -n -k -s --kill-after --signal -i -o -e -c -t -w");
const isEnvAssign = (t) => t.includes("=") && /^[A-Za-z_][A-Za-z0-9_]*=/.test(t);
const skipMetafsGlobalFlags = (tokens, cmdIdx) => {
  let subIdx = cmdIdx + 1;
  while (tokens[subIdx] === "--json" || tokens[subIdx] === "--dry-run") subIdx += 1;
  return subIdx;
};

function peelCommandWrappers(tokens) {
  let idx = 0;
  while (idx < tokens.length) {
    const tok = tokens[idx];
    if (SHELL_CONTROL_KEYWORDS.has(tok) || isEnvAssign(tok)) { idx += 1; continue; }
    const base = tok === "exec" || tok === "builtin" ? tok : baseName(tok);
    if ((tok !== "exec" && tok !== "builtin" && (base === "exec" || base === "builtin")) || !WRAPPER_BINS.has(base)) break;
    idx += 1;
    while (idx < tokens.length) {
      const t = tokens[idx];
      if (t === "--") { idx += 1; break; }
      if (base === "env" && (isEnvAssign(t) || t === "-i" || t === "-0" || t === "-v" || t.startsWith("--ignore") || t === "--null")) idx += 1;
      else if (WRAPPER_VAL_FLAGS.has(t)) idx += 2;
      else if (t.startsWith("-") && base !== "env" && (t === "-p" || t === "-v" || t === "-V" || t === "-c" || t === "-l" || /^-[0-9dimsu]+$/.test(t) || t.startsWith("--"))) idx += 1;
      else if (t.startsWith("-C") || t.startsWith("-S") || t.startsWith("-u")) idx += 1;
      else break;
    }
    if (base === "timeout" && idx < tokens.length) idx += 1;
  }
  return idx;
}

const hasUnsafeWrapperOption = (tokens, endIdx) =>
  tokens.slice(0, endIdx).some((t) => t === "-C" || t === "-S" || t.startsWith("--chdir") || t.startsWith("--split-string") || ((t.startsWith("-C") || t.startsWith("-S")) && t.length > 2));

function getShellCommandArg(tokens, startIdx) {
  if (!tokens[startIdx] || !SHELL_BIN_NAMES.has(baseName(tokens[startIdx]))) return null;
  for (let i = startIdx + 1; i < tokens.length; i += 1) {
    const t = tokens[i];
    if (t === "--") return null;
    if (t === "-o" || t === "+o") i += 1;
    else if (/^-[A-Za-z]*c[A-Za-z]*$/.test(t)) return tokens[i + 1] ?? null;
    else if (!t.startsWith("-") && !t.startsWith("+")) return null;
  }
  return null;
}

function unwrapMetafsExecSlice(tokens, words = null) {
  let curTokens = tokens, curWords = words, enteredExec = false;
  for (let hop = 0; hop < 6; hop += 1) {
    const cmdIdx = peelCommandWrappers(curTokens);
    if (cmdIdx >= curTokens.length || baseName(curTokens[cmdIdx]) !== "metafs") return { tokens: curTokens, words: curWords, cmdIdx, enteredExec };
    const subIdx = skipMetafsGlobalFlags(curTokens, cmdIdx), sub = curTokens[subIdx] || "";
    if (sub !== "exec" && sub !== "try" && !(sub === "sys" && curTokens[subIdx + 1] === "warm")) return { tokens: curTokens, words: curWords, cmdIdx, enteredExec };
    const sepIdx = curTokens.indexOf("--", subIdx + 1);
    if (sepIdx < 0 || sepIdx + 1 >= curTokens.length) return { tokens: curTokens, words: curWords, cmdIdx, enteredExec };
    curTokens = curTokens.slice(sepIdx + 1); curWords = curWords ? curWords.slice(sepIdx + 1) : null; enteredExec = true;
  }
  return { tokens: curTokens, words: curWords, cmdIdx: peelCommandWrappers(curTokens), enteredExec };
}

function extractShellHeredocScripts(seg, tokens, cmdIdx) {
  if (!seg.redirs.length) return [];
  const u = unwrapMetafsExecSlice(tokens), effTokens = u.enteredExec ? u.tokens : tokens, effIdx = u.enteredExec ? u.cmdIdx : cmdIdx;
  if (effIdx >= effTokens.length || !SHELL_BIN_NAMES.has(baseName(effTokens[effIdx])) || getShellCommandArg(effTokens, effIdx) !== null) return [];
  return seg.redirs.filter((r) => typeof r.heredocBody === "string" && r.heredocBody.length > 0).map((r) => r.heredocBody);
}

const GIT_GLOBAL_VALUE_FLAGS = wordSet("-C --git-dir --work-tree -c --namespace --exec-path --super-prefix --config-env");
const GIT_GLOBAL_BOOL_FLAGS = wordSet("-p --paginate -P --no-pager --no-replace-objects --bare --no-optional-locks --literal-pathspecs --glob-pathspecs --noglob-pathspecs --icase-pathspecs");
const GIT_INIT_VALUE_FLAGS = wordSet("-b --initial-branch --template --separate-git-dir --object-format --ref-format -c");

function inspectGitInvocation(tokens, gitIdx) {
  const repoHints = [];
  for (let j = gitIdx + 1; j < tokens.length; ) {
    const t = tokens[j];
    if (t === "--") return { subIdx: -1, repoHints };
    if (GIT_GLOBAL_BOOL_FLAGS.has(t)) { j += 1; continue; }
    const eq = t.indexOf("="), flag = eq >= 0 ? t.slice(0, eq) : t;
    if (GIT_GLOBAL_VALUE_FLAGS.has(flag)) {
      const val = eq >= 0 ? t.slice(eq + 1) : tokens[j + 1];
      if ((flag === "-C" || flag === "--git-dir" || flag === "--work-tree") && val) repoHints.push(flag === "--git-dir" && baseName(val) === ".git" ? path.dirname(val) : val);
      j += eq >= 0 ? 1 : 2;
    } else if ((t.startsWith("-C") || t.startsWith("-c")) && t.length > 2) { if (t.startsWith("-C")) repoHints.push(t.slice(2)); j += 1; }
    else if (t.startsWith("-")) j += 1;
    else return { subIdx: j, repoHints };
  }
  return { subIdx: -1, repoHints };
}

const getEffectiveTmpDir = () => path.resolve(process.env.TMPDIR || os.tmpdir() || "/tmp");
const getEffectiveHomeDir = (roots = null) => { const r = roots?.homeDir || process.env.HOME || os.homedir(); return r ? path.resolve(r) : ""; };

function expandEnvAndTilde(rawStr, { roots = null, rawSlice = "" } = {}) {
  if (typeof rawStr !== "string" || !rawStr) return rawStr;
  let cur = rawStr;
  const lookup = (n) => (n === "TMPDIR" ? getEffectiveTmpDir() : n === "HOME" ? getEffectiveHomeDir(roots) || undefined : undefined);
  if (cur.includes("${")) {
    cur = cur.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)(?:(?::-|-|:=|=|%%?)([^}]*))?\}/g, (orig, name, arg, offset, full) => {
      const v = lookup(name), isTrim = full.slice(offset + 2 + name.length).startsWith("%");
      if (v !== undefined) return isTrim && arg === "/" ? v.replace(/\/+$/, "") : v;
      return !isTrim && name !== "METAFS_HOME" && arg ? arg : orig;
    });
  }
  if (cur.includes("$") && /\$[A-Za-z_]/.test(cur)) cur = cur.replace(/\$([A-Za-z_][A-Za-z0-9_]*)/g, (orig, n) => lookup(n) ?? orig);
  if (cur.includes("~")) {
    const homeDir = getEffectiveHomeDir(roots), allowLeading = !rawSlice || (rawSlice[0] !== "'" && rawSlice[0] !== '"' && rawSlice[0] !== "\\");
    if (homeDir) cur = cur.replace(/(^|[=:])~(?=$|[/:])/g, (orig, pfx) => (pfx || allowLeading ? `${pfx}${homeDir}` : orig));
  }
  return cur;
}

const extractCdTargetWord = (seg, cmdIdx) => {
  for (let i = cmdIdx + 1; i < seg.words.length; i += 1) {
    const w = seg.words[i];
    if (w.value === "--") return seg.words[i + 1] || null;
    if (w.value !== "-L" && w.value !== "-P" && w.value !== "-e" && w.value !== "-@") return w;
  }
  return null;
};

// 5. Anti-Footgun Seatbelts (a) Worktree, (b) Git Init, (c) Outer Exec Redir
const formatWorktreeDenyReason = (s) => `This repository is managed by MetaFS: blocked \`git worktree add\` (${fmtSnippet(s)}). Create an isolated CoW workspace with \`metafs_prepare_worker\` or \`metafs create <name> --from host --json\` instead.`;
const formatGitInitDenyReason = (s, ws = "<ws>") => `MetaFS guardrail: blocked \`git init\` (${fmtSnippet(s)}) — MetaFS workspace \`work/\` intentionally has no \`.git\` directory; run read-only git queries via \`metafs exec ${ws} --no-slot --git-shim=readonly -- git status\` and checkpoint with \`metafs snap ${ws} -m "<msg>" --json\`.`;
const isScratchVarToken = (s) => (/^\$\{?[A-Za-z_]/.test(s) && !/^\$\{?(?:METAFS_HOME|PWD)\b/.test(s)) || /^\$\(mktemp\b/.test(s);

function isInsideMetafsWorkPath(candPath, hostRoots = []) {
  const norm = path.resolve(candPath);
  return [norm, safeRealOrResolved(norm)].some((p) => {
    const metafsDir = findEnclosingNodeWorkMetaDir(p);
    return Boolean(metafsDir && (hostRoots.some((hr) => hr && path.resolve(hr) === path.dirname(metafsDir)) || pathExistsSafe(path.join(metafsDir, "state.db"))));
  });
}

function findInitializedMetafsHostForPath(targetPath) {
  const norm = path.resolve(targetPath);
  const homeDir = getEffectiveHomeDir();
  const metafsHome = path.resolve(process.env.METAFS_HOME || (homeDir ? path.join(homeDir, ".metafs") : ".metafs"));
  const isRepoHost = (dir) =>
    pathExistsSafe(path.join(dir, ".git")) && !isMetafsBarrierDir(dir) &&
    path.resolve(dir, ".metafs") !== metafsHome && pathExistsSafe(path.join(dir, ".metafs", "state.db"));
  for (const start of [norm, safeRealOrResolved(norm)]) {
    for (let cur = start, parent; ; cur = parent) {
      if (path.basename(cur) === ".metafs" && isRepoHost(path.dirname(cur))) return path.dirname(cur);
      if (isRepoHost(cur)) return cur;
      if ((parent = path.dirname(cur)) === cur) break;
    }
  }
  return null;
}

function advanceSimpleSimCwd(seg, tokens, cmdIdx, simCwd) {
  if (cmdIdx >= tokens.length || (tokens[cmdIdx] !== "cd" && tokens[cmdIdx] !== "pushd")) return simCwd;
  const cdWord = extractCdTargetWord(seg, cmdIdx);
  if (!cdWord || cdWord.value === "-" || seg.opAfter === "|" || seg.opAfter === "|&" || seg.opAfter === "||") return simCwd;
  const expCd = expandEnvAndTilde(cdWord.value, { rawSlice: cdWord.raw });
  return /[$`*?[\]]/.test(expCd) ? simCwd : simCwd ? path.resolve(simCwd, expCd) : path.resolve(expCd);
}

function findGitCommandMatch(rawCmd, mode, opts = {}, depth = 0) {
  if (typeof rawCmd !== "string" || !rawCmd) return null;
  if (depth > 6) return /\bgit\b/.test(rawCmd) && (mode === "worktree" ? /\bworktree\b[\s\S]*\badd\b/ : /\binit\b/).test(rawCmd) ? rawCmd : null;
  const lex = opts.preLex || lexShellCommand(rawCmd);
  if (!lex.ok) {
    const re = mode === "worktree" ? /\bgit\b[^\n]*\bworktree\s+add\b/ : opts.hostOnlyWorkTargets ? /\.metafs\/nodes\/[^/\s"']+\/work\b[^\n]*\binit\b/ : /\bgit\b[^\n]*\binit\b/;
    return re.test(rawCmd) ? rawCmd : null;
  }
  if (!lex.hasSpecialCmd && !lex.substitutions.length) return null;
  const hasScoped = mode === "init" && Array.isArray(opts.forbiddenRoots) && opts.forbiddenRoots.length > 0;
  let normForbidden = null, simCwd = opts.baseDir ? path.resolve(opts.baseDir) : "";
  const recurse = (sub, cwd) => findGitCommandMatch(sub, mode, { ...opts, baseDir: cwd, preLex: null }, depth + 1);
  for (const seg of lex.segments) {
    if (!seg.hasSpecialCmd && !seg.substitutions.length) continue;
    for (const sub of seg.substitutions) { const m = recurse(sub, simCwd); if (m) return m; }
    if (!seg.hasSpecialCmd) continue;
    const u = unwrapMetafsExecSlice(seg.tokens, seg.words), effTokens = u.tokens, cmdIdx = u.cmdIdx;
    let activeCwd = simCwd;
    if (u.enteredExec && mode === "init") {
      const inferredHost = opts.hostRoots?.[0] ? path.resolve(opts.hostRoots[0]) : simCwd ? findInitializedMetafsHostForPath(simCwd) : null;
      activeCwd = opts.workDir ? path.resolve(opts.workDir) : inferredHost ? path.join(inferredHost, ".metafs", "nodes", "__exec__", "work") : simCwd;
    }
    const shellScript = cmdIdx < effTokens.length ? getShellCommandArg(effTokens, cmdIdx) : null;
    if (shellScript !== null) { const m = recurse(shellScript, activeCwd); if (m) return m; }
    for (const hd of extractShellHeredocScripts(seg, effTokens, cmdIdx)) { const m = recurse(hd, activeCwd); if (m) return m; }
    if (cmdIdx < effTokens.length && baseName(effTokens[cmdIdx]) === "git") {
      const { subIdx, repoHints } = inspectGitInvocation(effTokens, cmdIdx);
      if (mode === "worktree" && subIdx >= 0 && effTokens[subIdx] === "worktree" && effTokens.slice(subIdx + 1).find((t) => !t.startsWith("-")) === "add") {
        if (opts.targetDirs) {
          if (activeCwd) opts.targetDirs.push(activeCwd);
          for (const h of repoHints) opts.targetDirs.push(activeCwd && !path.isAbsolute(h) ? path.resolve(activeCwd, h) : h);
        }
        return effTokens.slice(cmdIdx).join(" ");
      }
      if (mode === "init" && subIdx >= 0 && effTokens[subIdx] === "init") {
        if (!opts.hostOnlyWorkTargets && !hasScoped) return effTokens.slice(cmdIdx).join(" ");
        if (hasScoped && !normForbidden) normForbidden = [...new Set(opts.forbiddenRoots.filter(Boolean).flatMap((r) => [path.resolve(r), safeRealOrResolved(r)]))];
        const extraGitDirs = [], applyDir = (rawArg, rawSlice, base) => {
          const exp = expandEnvAndTilde(rawArg, { rawSlice });
          return isScratchVarToken(exp) ? "/tmp/__scratch__" : base ? path.resolve(base, exp) : path.resolve(exp);
        };
        let initDir = repoHints.reduce((acc, h) => applyDir(h, "", acc), activeCwd);
        for (let k = subIdx + 1; k < effTokens.length; k += 1) {
          const arg = effTokens[k], w = u.words?.[k];
          if (arg === "--") { if (k + 1 < effTokens.length) initDir = applyDir(effTokens[k + 1], u.words?.[k + 1]?.raw || "", initDir); break; }
          if (arg === "--separate-git-dir" && k + 1 < effTokens.length) extraGitDirs.push(applyDir(effTokens[++k], u.words?.[k]?.raw || "", activeCwd));
          else if (arg.startsWith("--separate-git-dir=")) { const eq = w?.raw ? w.raw.indexOf("=") : -1; extraGitDirs.push(applyDir(arg.slice(19), eq >= 0 ? w.raw.slice(eq + 1) : "", activeCwd)); }
          else if (GIT_INIT_VALUE_FLAGS.has(arg)) k += 1;
          else if (!arg.startsWith("-")) { initDir = applyDir(arg, w?.raw || "", initDir); break; }
        }
        const targetDirs = [initDir, ...extraGitDirs].filter(Boolean);
        const bad = opts.hostOnlyWorkTargets ? targetDirs.some((d) => isInsideMetafsWorkPath(d, opts.hostRoots))
          : !targetDirs.length || targetDirs.some((d) => {
              const dLex = path.resolve(d), dReal = safeRealOrResolved(dLex);
              return isInsideMetafsWorkPath(dLex, normForbidden) || normForbidden.some((fr) => isInsideResolved(dLex, fr) || isInsideResolved(dReal, fr) || isInsideResolved(fr, dReal));
            });
        if (bad) return effTokens.slice(cmdIdx).join(" ");
      }
    }
    if (!u.enteredExec) simCwd = advanceSimpleSimCwd(seg, effTokens, cmdIdx, simCwd);
  }
  return null;
}

export const findGitInitMatch = (rawCmd, opts = {}, depth = 0) => findGitCommandMatch(rawCmd, "init", opts, depth);
export const commandHasGitInit = (rawCmd, opts = {}) => Boolean(findGitInitMatch(rawCmd, opts));

export function extractShellCommand(args) {
  if (!args || typeof args !== "object") return "";
  for (const key of SHELL_CMD_KEYS) {
    if (typeof args[key] === "string" && args[key].trim()) return args[key];
  }
  return "";
}

export function detectWorktreeIntercept(toolName, args, baseCwd = "", preLex = null) {
  const name = String(toolName || ""), a = args && typeof args === "object" ? args : {};
  if (name === "EnterWorktree") {
    return {
      kind: "enter_worktree",
      reason: "MetaFS is initialized in this repository: blocked `EnterWorktree` (cold `git worktree`). Call MCP tool `metafs_prepare_worker` or run `metafs create <name> --from host --json` instead.",
    };
  }
  if ((name === "Agent" || name === "Task") && String(a.isolation || "").toLowerCase() === "worktree") {
    return {
      kind: "agent_worktree",
      reason: `MetaFS is initialized in this repository: blocked \`${name}(isolation: "worktree")\`. Provision a CoW workspace via \`metafs_prepare_worker\` (or \`metafs create <name> --from host --json\`) and point the subagent at its \`work_path\`.`,
    };
  }
  if (SHELL_TOOLS.has(name)) {
    const rawCmd = extractShellCommand(a);
    if (!rawCmd) return null;
    const targetDirs = [], match = findGitCommandMatch(rawCmd, "worktree", { baseDir: baseCwd, targetDirs, preLex }, 0);
    return match ? { kind: "git_worktree_add", reason: formatWorktreeDenyReason(match), targetDirs } : null;
  }
  if (/swarm/i.test(name)) {
    const ws = String(a.workspace || "").toLowerCase();
    if (String(a.action || "").toLowerCase() === "add" && (ws === "share" || ws === "branch")) {
      return { kind: "swarm_worktree", reason: `This repository is managed by MetaFS: blocked \`${name}\` with \`workspace: "${ws}"\` (creates a cold git worktree/clone). Call \`metafs_prepare_worker\` (or \`metafs create <name> --from host --json\`) first, then spawn the worker with \`workspace: "inherit"\` using \`worker_brief\`.` };
    }
  } else if (/subagent/i.test(name)) {
    const ws = String(a.Workspace ?? a.workspace ?? "").toLowerCase();
    if (ws === "share" || ws === "branch") {
      return { kind: "subagent_worktree", reason: `This repository is managed by MetaFS: blocked \`${name}\` with \`Workspace: "${ws}"\` (creates a cold git worktree/clone). Provision a MetaFS workspace via \`metafs_prepare_worker\` / \`metafs create\` and invoke the subagent with \`Workspace: "inherit"\` targeting \`work_path\`.` };
    }
  }
  return null;
}

function isOuterHostClobberTarget(rawTarget, curCwd, rawSlice = "") {
  if (typeof rawTarget !== "string" || !rawTarget || rawTarget === "/dev/null" || rawTarget === "-") return null;
  const base = curCwd ? path.resolve(curCwd) : process.cwd(), expanded = expandEnvAndTilde(rawTarget, { rawSlice });
  if (!expanded || expanded === "/dev/null" || expanded === "-" || expanded === "/dev" || expanded.startsWith("/dev/") || isScratchVarToken(expanded)) return null;
  const homeDir = getEffectiveHomeDir(), metafsHome = path.resolve(process.env.METAFS_HOME || (homeDir ? path.join(homeDir, ".metafs") : ".metafs"));
  if (/^\$\{?METAFS_HOME\b/.test(expanded)) return { hostRoot: metafsHome, resolvedTarget: expanded };
  const absLex = path.resolve(base, expanded), absReal = safeRealOrResolved(absLex);
  for (const pd of homeDir ? [metafsHome, path.join(homeDir, ".metafs"), path.join(homeDir, ".gemini", "config", "plugins")] : [metafsHome]) {
    if (isInsideResolved(absLex, pd) || isInsideResolved(absReal, safeRealOrResolved(pd))) return { hostRoot: pd, resolvedTarget: absLex };
  }
  const hostRoot = findInitializedMetafsHostForPath(absLex) || findInitializedMetafsHostForPath(absReal) || findInitializedMetafsHostForPath(base);
  if (!hostRoot) return null;
  const hostReal = safeRealOrResolved(hostRoot);
  return (!isInsideResolved(absLex, hostRoot) && !isInsideResolved(absReal, hostReal)) ||
    (isInsideMetafsWorkPath(absLex, [hostRoot, hostReal]) && isInsideMetafsWorkPath(absReal, [hostRoot, hostReal])) ? null : { hostRoot, resolvedTarget: absLex };
}

export function findOuterMetafsExecHostWriteReason(rawCmd, baseCwd = "", preLex = null, depth = 0) {
  if (typeof rawCmd !== "string" || !rawCmd || depth > 4) return null;
  return withRealPathCache(() => {
    const lex = preLex || lexShellCommand(rawCmd);
    if (!lex.ok || (!lex.hasSpecialCmd && depth === 0)) return null;
    let simCwd = baseCwd ? path.resolve(baseCwd) : process.cwd(), activeExec = null;
    const groupStack = [];
    for (const seg of lex.segments) {
      for (const g of seg.groupOpens) groupStack.push({ kind: g, cwd: simCwd });
      if (seg.opBefore !== "|" && seg.opBefore !== "|&" && !(!seg.words.length && seg.groupCloses.length)) activeExec = null;
      const tokens = seg.tokens, cmdIdx = peelCommandWrappers(tokens), cmdBase = cmdIdx < tokens.length ? baseName(tokens[cmdIdx]) : "";
      const shellScript = cmdIdx < tokens.length ? getShellCommandArg(tokens, cmdIdx) : null;
      if (shellScript !== null && cmdBase !== "metafs") {
        const subReason = findOuterMetafsExecHostWriteReason(shellScript, simCwd, null, depth + 1);
        if (subReason) return subReason;
      }
      if (cmdBase === "metafs") {
        const subIdx = skipMetafsGlobalFlags(tokens, cmdIdx), sub = tokens[subIdx] || "", isSysWarm = sub === "sys" && tokens[subIdx + 1] === "warm";
        if (sub === "exec" || sub === "try" || isSysWarm) {
          const parsed = isSysWarm ? null : parseWsSubcmdArgs("exec", tokens.slice(subIdx + 1), "<ws>");
          activeExec = { subLabel: isSysWarm ? "sys warm" : sub, wsName: parsed?.targetWs || "<ws>" };
        }
      }
      if (activeExec) {
        const execPrefix = activeExec.subLabel === "sys warm" ? "metafs sys warm" : `metafs ${activeExec.subLabel} ${activeExec.wsName} --git-shim=readonly`;
        for (const r of seg.redirs) {
          if (r.isFdDup || !r.target || !r.op.includes(">")) continue;
          const redirCwd = r.afterCloses > 0 && groupStack.length >= r.afterCloses ? groupStack[groupStack.length - r.afterCloses].cwd : simCwd;
          const hit = isOuterHostClobberTarget(r.target.value, redirCwd, r.target.raw);
          if (hit) return `MetaFS guardrail: outer-shell redirection \`${r.op} ${fmtSnippet(r.target.raw || r.target.value)}\` on \`metafs ${activeExec.subLabel}\` executes in host directory \`${redirCwd}\` and would clobber \`${hit.resolvedTarget}\` before entering \`work/\` — move the redirection inside \`sh -c\`: \`${execPrefix} -- sh -c '<cmd> ${r.op} ${r.target.raw || r.target.value}'\`.`;
        }
        if ((seg.opBefore === "|" || seg.opBefore === "|&") && cmdBase === "tee") {
          for (let k = cmdIdx + 1; k < tokens.length; k += 1) {
            if (tokens[k] === "--" || (tokens[k].startsWith("-") && tokens[k].length > 1)) continue;
            const w = seg.words[k], hit = isOuterHostClobberTarget(tokens[k], simCwd, w?.raw || "");
            if (hit) return `MetaFS guardrail: piped \`tee ${fmtSnippet(tokens[k])}\` after \`metafs ${activeExec.subLabel}\` runs in host directory \`${simCwd}\` and would clobber \`${hit.resolvedTarget}\` — wrap the pipeline inside \`sh -c\`: \`${execPrefix} -- sh -c '<cmd> | tee ${w?.raw || tokens[k]}'\`.`;
          }
        }
      }
      simCwd = advanceSimpleSimCwd(seg, tokens, cmdIdx, simCwd);
      for (const g of seg.groupCloses) { const snap = groupStack.pop(); if (g === "(" && snap) simCwd = snap.cwd; }
    }
    return null;
  });
}

// 6. Anti-Footgun Seatbelt (d): Transparent Workspace Shell Path Guard
const SEARCH_BINS = wordSet("rg grep egrep fgrep");
const SEARCH_VAL_LONG = wordSet("--file --pre --exclude-from --glob --iglob --type --type-not --max-count --include --exclude --exclude-dir --color --label --replace -A -B -C -m -g -t -T");
const TEXT_MSG_CMDS = wordSet("commit tag notes merge");

function getExemptWordIndices(seg) {
  const out = new Set(), tokens = seg.tokens;
  let cmdIdx = peelCommandWrappers(tokens);
  if (cmdIdx >= tokens.length || getShellCommandArg(tokens, cmdIdx) !== null) return out;
  let base = baseName(tokens[cmdIdx]), argStart = cmdIdx + 1, msgMode = null;
  if (base === "metafs") {
    const subIdx = skipMetafsGlobalFlags(tokens, cmdIdx);
    if (tokens[subIdx] === "snap") { msgMode = "m"; argStart = subIdx + 1; }
    else {
      const sepIdx = tokens.indexOf("--", subIdx + 1);
      if (sepIdx < 0 || sepIdx + 1 >= tokens.length) return out;
      cmdIdx = sepIdx + 1 + peelCommandWrappers(tokens.slice(sepIdx + 1));
      if (cmdIdx >= tokens.length || getShellCommandArg(tokens, cmdIdx) !== null) return out;
      base = baseName(tokens[cmdIdx]); argStart = cmdIdx + 1;
    }
  }
  if (!msgMode && (base === "echo" || (base === "printf" && !tokens.slice(argStart).some((t) => t !== "--" && t.startsWith("-v"))))) {
    for (let i = argStart; i < seg.words.length; i += 1) out.add(i);
    return out;
  }
  if (!msgMode && base === "git") {
    const subIdx = inspectGitInvocation(tokens, cmdIdx).subIdx, sub = tokens[subIdx];
    if (TEXT_MSG_CMDS.has(sub)) { msgMode = "m"; argStart = subIdx + 1; } else if (sub === "grep") argStart = subIdx + 1; else return out;
  } else if (!msgMode && base === "gh") {
    let subIdx = argStart;
    while (tokens[subIdx] === "-R" || tokens[subIdx] === "--repo") subIdx += 2;
    if (tokens[subIdx]?.startsWith("--repo=")) subIdx += 1;
    if (tokens[subIdx] !== "pr" && tokens[subIdx] !== "issue") return out;
    msgMode = "gh"; argStart = subIdx + 1;
  } else if (!msgMode && !SEARCH_BINS.has(base)) return out;

  if (msgMode) {
    const valRe = msgMode === "gh" ? /^-(?:m|-message|t|-title|b|-body)$/ : /^-(?:m|-message)$/;
    const eqRe = msgMode === "gh" ? /^(?:--(?:message|title|body)=|-[mtb].+)/ : /^(?:--message=|-m.+)/;
    for (let i = argStart; i < seg.words.length; i += 1) {
      const t = seg.words[i].value;
      if (t === "--") break;
      if (valRe.test(t)) { if (i + 1 < seg.words.length) out.add(++i); } else if (eqRe.test(t)) out.add(i);
    }
    return out;
  }
  let hasExplicit = false, firstPos = -1, afterDash = false;
  for (let i = argStart; i < tokens.length; i += 1) {
    const t = tokens[i];
    if (!afterDash && t.startsWith("-") && t.length > 1) {
      if (t === "--") afterDash = true;
      else if (t === "-e" || t === "--regexp") { hasExplicit = true; if (++i < tokens.length) out.add(i); }
      else if (t.startsWith("--regexp=") || (t.startsWith("-e") && t.length > 2)) { hasExplicit = true; out.add(i); }
      else if (t === "-f" || t === "--file") { hasExplicit = true; i += 1; }
      else if (t.startsWith("--file=") || (t.startsWith("-f") && t.length > 2)) hasExplicit = true;
      else if (SEARCH_VAL_LONG.has(t) || (!t.startsWith("--") && t.length === 2 && "fgmABCdDEtTjrO".includes(t[1]))) i += 1;
      continue;
    }
    if (firstPos < 0) firstPos = i;
  }
  if (!hasExplicit && firstPos >= 0) out.add(firstPos);
  return out;
}

function buildShellGuardConfig(roots, extra = {}) {
  const normList = (arr) => [...new Set(arr.filter((p) => typeof p === "string" && p.length > 1 && p !== path.sep).map((p) => path.resolve(p)))];
  const workDirs = normList([roots.workRoot, roots.workReal, ...(Array.isArray(extra.extraWorkRoots) ? extra.extraWorkRoots : [])]).sort((a, b) => b.length - a.length);
  const runtimeDirs = normList([roots.runtimeOwnRoot, roots.runtimeOwnReal, ...(Array.isArray(extra.extraRuntimeRoots) ? extra.extraRuntimeRoots : [])]);
  const allowDirs = normList([...workDirs, ...runtimeDirs]).sort((a, b) => b.length - a.length);
  const hostDirs = normList([roots.hostRoot, roots.hostReal, ...(Array.isArray(extra.extraHostRoots) ? extra.extraHostRoots : [])]);
  const forbidden = [...hostDirs, roots.hostMetafsRoot, roots.hostMetafsReal, ...hostDirs.map((h) => path.join(h, ".metafs")), roots.nodesDirReal, roots.metafsHome, roots.metafsHomeReal, process.env.PLUGIN_ROOT, process.env.METAFS_JAIL_CACHE_DIR];
  if (roots.homeDir) {
    const pluginsDir = path.join(roots.homeDir, ".gemini", "config", "plugins"), homeMetafs = path.join(roots.homeDir, ".metafs");
    forbidden.push(pluginsDir, safeRealOrResolved(pluginsDir), homeMetafs, safeRealOrResolved(homeMetafs));
  }
  const preserveInitialCwd = extra.preserveInitialCwd === true;
  let initialCwd = roots.workRoot ? path.resolve(roots.workRoot) : "";
  if (typeof extra.initialCwd === "string" && extra.initialCwd.trim()) {
    const candCwd = path.resolve(extra.initialCwd.trim()), candReal = safeRealOrResolved(candCwd);
    if (preserveInitialCwd || workDirs.some((w) => isInsideResolved(candCwd, w) || isInsideResolved(candReal, w))) initialCwd = candCwd;
  }
  return {
    workDirs, minWorkLen: workDirs.length ? workDirs[workDirs.length - 1].length : 0,
    runtimeDirs, allowDirs, hostDirs, forbiddenDirs: normList(forbidden),
    safeTmpRoots: new Set(["/tmp", "/private/tmp", os.tmpdir(), safeRealOrResolved(os.tmpdir())].filter(Boolean).map((p) => path.resolve(p))),
    initialCwd, preserveInitialCwd, wsLabel: extra.wsLabel || "",
  };
}

const DOTDOT_SEG_RE = /(?:^|\/)\.\.(?:\/|$)/;
const DOTDOT_TOKEN_RE = /(?:^|[\/\s'"=:,;&|(<])\.\.(?:$|[\/\s'"&|;:,)>])/;
const CONTROL_PLANE_SEG_RE = /(?:^|[\/\s'"=:,;&|(<])(?:-[A-Za-z]+)?(?:\.metafs|ro-gitdir)(?:$|[\/\s'"&|;:,)>])/;
const HOST_CWD_BLOCKED_BINS = wordSet("git cargo npm pnpm yarn bun zig make gmake cmake ninja pytest python python3 node sqlite3 rm mv cp dd install patch tar unzip zip touch truncate chmod chown sed perl ruby");

const formatShellGuardDeny = (detail, roots, guardCfg) =>
  `MetaFS guardrail: ${detail} — use workspace-relative paths inside \`${roots.workRoot || guardCfg.initialCwd || "work"}/\` (or \`${roots.workRoot || guardCfg.initialCwd || "work"}/<file>\`) and query MetaFS state via \`${guardCfg.wsLabel ? `metafs status ${guardCfg.wsLabel} --json` : "metafs ls --json"}\`.`;

const staysInsideAllowedWorkspace = (lexPath, realPath, guardCfg, isWriteRedir = false) =>
  (guardCfg.workDirs.some((w) => isInsideResolved(lexPath, w)) && guardCfg.workDirs.some((w) => isInsideResolved(realPath, w))) ||
  Boolean(!isWriteRedir && guardCfg.runtimeDirs.length && guardCfg.runtimeDirs.some((rt) => isInsideResolved(lexPath, rt)) && guardCfg.runtimeDirs.some((rt) => isInsideResolved(realPath, rt)));

function resolvePathComponentsReal(targetPath, baseDir, guardCfg = null, isWriteRedir = false) {
  const isAbs = path.isAbsolute(targetPath), startRes = resolveRealPathFollowingDangling(isAbs ? path.sep : baseDir);
  if (!startRes.ok) return startRes;
  let curReal = startRes.real, curLex = isAbs ? path.sep : path.resolve(baseDir);
  let enteredAllowed = Boolean(guardCfg && staysInsideAllowedWorkspace(curLex, curReal, guardCfg, isWriteRedir));
  for (const part of targetPath.split("/")) {
    if (!part || part === ".") continue;
    if (part === "..") {
      curReal = path.dirname(curReal); curLex = path.dirname(curLex);
      if (enteredAllowed && guardCfg && !staysInsideAllowedWorkspace(curLex, curReal, guardCfg, isWriteRedir)) return { escaped: true };
    } else {
      curLex = path.join(curLex, part);
      const nextRes = resolveRealPathFollowingDangling(path.join(curReal, part));
      if (!nextRes.ok) return nextRes;
      curReal = nextRes.real;
      if (!enteredAllowed && guardCfg && staysInsideAllowedWorkspace(curLex, curReal, guardCfg, isWriteRedir)) enteredAllowed = true;
    }
  }
  return { ok: true, lex: curLex, real: curReal };
}

const hasControlPlaneRelPath = (absLex, guardCfg) => {
  const matchedAllow = guardCfg.allowDirs.find((a) => isInsideResolved(absLex, a));
  return Boolean(matchedAllow && /(?:^|\/)(?:\.metafs|ro-gitdir)(?:\/|$)/.test(path.relative(matchedAllow, absLex)));
};

function checkSingleAbsPath(absCandidate, guardCfg, isWriteRedir = false) {
  if (!absCandidate || absCandidate.charCodeAt(0) !== 47) return null;
  const hasDotDot = absCandidate.includes("..") && DOTDOT_SEG_RE.test(absCandidate);
  if (!hasDotDot && guardCfg.workDirs.some((w) => absCandidate === w || absCandidate.startsWith(`${w}/`))) {
    return !absCandidate.includes(".metafs", guardCfg.minWorkLen) && !absCandidate.includes("ro-gitdir", guardCfg.minWorkLen)
      ? null : (hasControlPlaneRelPath(path.resolve(absCandidate), guardCfg) ? absCandidate : null);
  }
  const startedInAllowed = guardCfg.allowDirs.some((a) => absCandidate === a || absCandidate.startsWith(`${a}/`)), normLex = path.posix.normalize(path.resolve(absCandidate));
  const res = hasDotDot ? resolvePathComponentsReal(absCandidate, path.sep, guardCfg, isWriteRedir) : resolveRealPathFollowingDangling(absCandidate);
  if (!res.ok || res.escaped) return absCandidate;
  const realPath = res.real;
  if (startedInAllowed && !staysInsideAllowedWorkspace(normLex, realPath, guardCfg, isWriteRedir)) return absCandidate;
  if (staysInsideAllowedWorkspace(normLex, realPath, guardCfg, isWriteRedir)) return hasControlPlaneRelPath(normLex, guardCfg) || hasControlPlaneRelPath(realPath, guardCfg) ? absCandidate : null;
  if (isWriteRedir && guardCfg.runtimeDirs.some((rt) => isInsideResolved(normLex, rt) || isInsideResolved(realPath, rt))) return absCandidate;
  return guardCfg.forbiddenDirs.some((fd) => isInsideResolved(normLex, fd) || isInsideResolved(realPath, fd)) ? absCandidate : null;
}

function inspectAbsPathsInToken(val, guardCfg, isWriteRedir = false) {
  if (!val.includes("/")) return { hit: null, allAbsAllowed: false };
  const eq = val.indexOf("=");
  const absPart = val.charCodeAt(0) === 47 ? val : eq > 0 && val.charCodeAt(eq + 1) === 47 ? val.slice(eq + 1) : /^-[A-Za-z]\//.test(val) ? val.slice(2) : null;
  if (absPart && !absPart.includes(":/")) return checkSingleAbsPath(absPart, guardCfg, isWriteRedir) ? { hit: absPart, allAbsAllowed: false } : { hit: null, allAbsAllowed: true };
  if (val.includes(":/")) {
    const rhs = absPart || (eq > 0 && !val.slice(0, eq).includes("?") ? val.slice(eq + 1) : val);
    let sawAbs = false;
    for (const piece of rhs.split(":")) {
      if (piece.charCodeAt(0) !== 47) continue;
      sawAbs = true;
      if (checkSingleAbsPath(piece, guardCfg, isWriteRedir)) return { hit: piece, allAbsAllowed: false };
    }
    if (absPart && absPart.includes("..") && DOTDOT_SEG_RE.test(absPart) && checkSingleAbsPath(absPart, guardCfg, isWriteRedir)) return { hit: absPart, allAbsAllowed: false };
    return { hit: null, allAbsAllowed: Boolean(absPart && sawAbs) };
  }
  return { hit: null, allAbsAllowed: false };
}

function checkDotDotInToken(val, activeCwd, guardCfg, isWriteRedir = false) {
  if (!val.includes("..")) return null;
  const cands = [];
  for (const rawPiece of val.split(/[\s'"`=(,:;\[\{)]+/)) {
    if (!rawPiece || !rawPiece.includes("..")) continue;
    const piece = /^-[A-Za-z](?=\.\.(?:\/|$)|\/)/.test(rawPiece) ? rawPiece.slice(2) : rawPiece;
    if (DOTDOT_SEG_RE.test(piece) && !cands.includes(piece)) cands.push(piece);
  }
  if (!cands.length) return null;
  if (!activeCwd) return cands[0];
  for (const cand of cands) {
    const walkRes = resolvePathComponentsReal(cand, activeCwd, guardCfg, isWriteRedir);
    if (!walkRes.ok || walkRes.escaped || !staysInsideAllowedWorkspace(walkRes.lex, walkRes.real, guardCfg, isWriteRedir) ||
        hasControlPlaneRelPath(walkRes.lex, guardCfg) || hasControlPlaneRelPath(walkRes.real, guardCfg)) return cand;
  }
  return null;
}

function checkTokenOrRedirPath(rawVal, rawDisplay, activeCwd, roots, guardCfg, { isWriteRedir = false, redirPrefix = "", isCdArg = false } = {}) {
  if (rawVal.includes("METAFS_HOME") && /\$METAFS_HOME\b|\$\{METAFS_HOME\}/.test(rawVal)) return formatShellGuardDeny(`token \`${fmtSnippet(rawDisplay)}\` references protected \`$METAFS_HOME\``, roots, guardCfg);
  if (rawVal.includes("metafs-jail-cache")) return formatShellGuardDeny(`token \`${fmtSnippet(rawDisplay)}\` references protected \`metafs-jail-cache\``, roots, guardCfg);
  let val = rawVal;
  if (isCdArg && activeCwd && !path.isAbsolute(val)) {
    const resolvedCd = path.resolve(activeCwd, val);
    if (guardCfg.workDirs.some((w) => isInsideResolved(resolvedCd, w))) val = resolvedCd;
  }
  const { hit: absHit, allAbsAllowed } = inspectAbsPathsInToken(val, guardCfg, isWriteRedir);
  if (absHit) return formatShellGuardDeny(`path \`${fmtSnippet(absHit)}\` resolves outside allowed workspace`, roots, guardCfg);
  const dotHit = checkDotDotInToken(val, activeCwd, guardCfg, isWriteRedir);
  if (dotHit) return formatShellGuardDeny(`relative traversal \`${fmtSnippet(dotHit)}\` escapes workspace \`work/\``, roots, guardCfg);
  if (!allAbsAllowed) {
    if ((val.includes(".metafs") || val.includes("ro-gitdir")) && CONTROL_PLANE_SEG_RE.test(val)) return formatShellGuardDeny(`token \`${fmtSnippet(rawDisplay)}\` accesses MetaFS control-plane path (\`.metafs\` / \`ro-gitdir\`)`, roots, guardCfg);
    if (redirPrefix && activeCwd && !val.startsWith("$") && guardCfg.workDirs.length && !guardCfg.workDirs.some((w) => isInsideResolved(activeCwd, w)) && !path.isAbsolute(val) && val !== "/dev/null" && val !== "-") {
      if (checkSingleAbsPath(path.resolve(activeCwd, val), guardCfg, isWriteRedir)) {
        const wsHint = guardCfg.wsLabel || "<ws>", kind = isWriteRedir ? "write redirection" : "redirection";
        const hostTarget = path.join(activeCwd, fmtSnippet(val, 64)), workTarget = roots.workRoot ? path.join(roots.workRoot, fmtSnippet(val, 64)) : val;
        return `MetaFS guardrail: ${kind} \`${fmtSnippet(`${redirPrefix}${val}`)}\` in outer shell directory \`${activeCwd}\` resolves to \`${hostTarget}\` outside workspace \`${roots.workRoot}\` — \`cd "${roots.workRoot}"\` first, redirect to \`"${workTarget}"\`, or run via \`metafs exec ${wsHint} --git-shim=readonly -- sh -c '...'\`.`;
      }
    }
  }
  return null;
}

function findForbiddenShellPathReason(rawCmd, roots, guardCfg, depth = 0, inheritedCwd = undefined, preLex = null) {
  if (typeof rawCmd !== "string" || !rawCmd) return null;
  if (depth > 4) return formatShellGuardDeny("nested shell command depth exceeded (fail-closed)", roots, guardCfg);
  const lex = preLex || lexShellCommand(rawCmd);
  if (!lex.ok) {
    if (lex.fatal) return formatShellGuardDeny(`blocked NUL/invalid escape in shell command (${lex.error}: \`${fmtSnippet(rawCmd)}\`, fail-closed)`, roots, guardCfg);
    return /\$METAFS_HOME\b|\$\{METAFS_HOME\}|metafs-jail-cache/.test(rawCmd) || CONTROL_PLANE_SEG_RE.test(rawCmd) || DOTDOT_TOKEN_RE.test(rawCmd)
      ? formatShellGuardDeny(`unparseable command (${lex.error}) contains \`..\` or MetaFS control-plane token \`${fmtSnippet(rawCmd)}\``, roots, guardCfg) : null;
  }

  let simCwd = inheritedCwd !== undefined ? inheritedCwd : guardCfg.workDirs.length ? guardCfg.initialCwd : "", prevCwd = null;
  let inWorkCwd = Boolean(simCwd && guardCfg.workDirs.some((w) => isInsideResolved(simCwd, w)));
  const syncInWork = () => { inWorkCwd = Boolean(simCwd && guardCfg.workDirs.some((w) => isInsideResolved(simCwd, w))); };
  const recurse = (sub, cwd) => findForbiddenShellPathReason(sub, roots, guardCfg, depth + 1, cwd);
  const groupStack = [];

  for (const seg of lex.segments) {
    if (!seg.anyWordNeedsScan && !seg.hasSpecialCmd && !seg.redirs.length && !seg.substitutions.length &&
        !seg.groupOpens.length && !seg.groupCloses.length && (!guardCfg.preserveInitialCwd || inWorkCwd)) continue;

    for (const g of seg.groupOpens) groupStack.push({ kind: g, cwd: simCwd, prevCwd });
    const tokens = seg.tokens;
    let cmdIdx = 0, metafsExecSepWordIdx = -1, segCwd = simCwd;
    if (tokens.length && (SHELL_CONTROL_KEYWORDS.has(tokens[0]) || isEnvAssign(tokens[0]) || WRAPPER_BINS.has(baseName(tokens[0])))) cmdIdx = peelCommandWrappers(tokens);
    const cmdBase = cmdIdx < tokens.length ? baseName(tokens[cmdIdx]) : "";

    if (SHELL_BIN_NAMES.has(cmdBase)) {
      const shellScript = getShellCommandArg(tokens, cmdIdx);
      if (shellScript !== null) { const r = recurse(shellScript, segCwd); if (r) return r; }
    } else if (cmdBase === "metafs") {
      const u = unwrapMetafsExecSlice(tokens, seg.words);
      if (u.enteredExec) {
        metafsExecSepWordIdx = tokens.length - u.tokens.length - 1;
        const innerScript = u.cmdIdx < u.tokens.length ? getShellCommandArg(u.tokens, u.cmdIdx) : null;
        if (innerScript !== null) { const r = recurse(innerScript, roots.workRoot || segCwd); if (r) return r; }
      }
    }
    for (const sub of seg.substitutions) { const r = recurse(sub, simCwd); if (r) return r; }

    for (const redir of seg.redirs) {
      if (typeof redir.heredocBody === "string") {
        for (const hd of extractShellHeredocScripts(seg, tokens, cmdIdx)) { const r = recurse(hd, metafsExecSepWordIdx >= 0 && roots.workRoot ? roots.workRoot : segCwd); if (r) return r; }
        continue;
      }
      if (!redir.target || redir.isFdDup) continue;
      const redirCwd = redir.afterCloses > 0 && groupStack.length >= redir.afterCloses ? groupStack[groupStack.length - redir.afterCloses].cwd : simCwd;
      const tv = expandEnvAndTilde(redir.target.noSub, { roots, rawSlice: redir.target.raw });
      if (redir.op === "<<<") {
        if (SHELL_BIN_NAMES.has(cmdBase) && getShellCommandArg(tokens, cmdIdx) === null) { const r = recurse(tv, segCwd); if (r) return r; }
        continue;
      }
      const deny = checkTokenOrRedirPath(tv, `${redir.op} ${redir.target.raw || tv}`, redirCwd, roots, guardCfg, { isWriteRedir: redir.op.includes(">"), redirPrefix: `${redir.fd && redir.fd !== "&" ? redir.fd : ""}${redir.op}` });
      if (deny) return deny;
    }

    let isGitInit = false;
    if (cmdBase === "git" && segCwd) {
      const { subIdx, repoHints } = inspectGitInvocation(tokens, cmdIdx);
      isGitInit = subIdx >= 0 && tokens[subIdx] === "init";
      if (repoHints.length) {
        const hinted = path.resolve(segCwd, expandEnvAndTilde(repoHints[repoHints.length - 1]));
        if (guardCfg.workDirs.some((w) => isInsideResolved(hinted, w))) segCwd = hinted;
      }
    }
    if (guardCfg.preserveInitialCwd && cmdBase && !isGitInit && HOST_CWD_BLOCKED_BINS.has(cmdBase) && segCwd &&
        guardCfg.hostDirs.some((h) => isInsideResolved(segCwd, h)) && !guardCfg.workDirs.some((w) => isInsideResolved(segCwd, w))) {
      return `MetaFS guardrail: command \`${fmtSnippet(seg.raw)}\` runs \`${cmdBase}\` directly in host repository \`${segCwd}\` instead of workspace \`${roots.workRoot}\` — \`cd "${roots.workRoot}"\` first or run \`metafs exec ${guardCfg.wsLabel || "<ws>"} --git-shim=readonly -- ${fmtSnippet(seg.raw, 60)}\`.`;
    }

    if (seg.anyWordNeedsScan) {
      let exemptIndices = null;
      for (let wIdx = 0; wIdx < seg.words.length; wIdx += 1) {
        const w = seg.words[wIdx];
        if (!w.needsScan) continue;
        if (exemptIndices === null) exemptIndices = getExemptWordIndices(seg);
        if (exemptIndices.has(wIdx) && !w.hasVarExpansion && !DOTDOT_TOKEN_RE.test(w.noSub) && !inspectAbsPathsInToken(w.noSub, guardCfg, false).hit) continue;
        const expanded = expandEnvAndTilde(w.noSub, { roots, rawSlice: w.raw });
        if (!mayNeedTokenPathScan(expanded)) continue;
        const wordCwd = metafsExecSepWordIdx >= 0 && wIdx > metafsExecSepWordIdx && roots.workRoot ? roots.workRoot : segCwd;
        const deny = checkTokenOrRedirPath(expanded, w.raw || w.value, wordCwd, roots, guardCfg, { isCdArg: (cmdBase === "cd" || cmdBase === "pushd") && wIdx > cmdIdx });
        if (deny) return deny;
      }
    }

    if (guardCfg.workDirs.length && (cmdBase === "cd" || cmdBase === "pushd") && tokens[cmdIdx] === cmdBase) {
      const inPipeOrOr = seg.opAfter === "|" || seg.opAfter === "|&" || seg.opAfter === "||", cdWord = extractCdTargetWord(seg, cmdIdx);
      if (!cdWord) return formatShellGuardDeny(`bare \`${cmdBase}\` jumps to \`$HOME\` outside workspace \`work/\``, roots, guardCfg);
      if (cdWord.value === "-") {
        if (!prevCwd) return formatShellGuardDeny(`\`${cmdBase} -\` jumps to unknown external \`$OLDPWD\` outside workspace \`work/\``, roots, guardCfg);
        if (!inPipeOrOr) { [simCwd, prevCwd] = [prevCwd, simCwd]; syncInWork(); }
      } else {
        const expCd = expandEnvAndTilde(cdWord.value, { roots, rawSlice: cdWord.raw });
        if (/[$`*?[\]]/.test(expCd)) { if (!inPipeOrOr) { simCwd = ""; inWorkCwd = false; } }
        else if (simCwd) {
          const walkRes = resolvePathComponentsReal(expCd, simCwd, guardCfg, false), resolvedReal = walkRes.ok ? walkRes.real : "";
          const hitsParent = walkRes.ok && !guardCfg.workDirs.some((w) => isInsideResolved(walkRes.lex, w) || isInsideResolved(resolvedReal, w)) &&
            !guardCfg.safeTmpRoots.has(walkRes.lex) && !guardCfg.safeTmpRoots.has(resolvedReal) &&
            [...guardCfg.hostDirs, roots.metafsHome, roots.metafsHomeReal].filter(Boolean).some((t) => isInsideResolved(t, walkRes.lex) || isInsideResolved(t, resolvedReal));
          if (!walkRes.ok || walkRes.escaped || hitsParent) return formatShellGuardDeny(`\`${cmdBase} ${fmtSnippet(cdWord.raw || expCd)}\` leaves workspace \`work/\``, roots, guardCfg);
          if (!inPipeOrOr) { prevCwd = simCwd; simCwd = walkRes.lex; syncInWork(); }
        }
      }
    }
    for (const g of seg.groupCloses) { const snap = groupStack.pop(); if (g === "(" && snap) { simCwd = snap.cwd; prevCwd = snap.prevCwd; syncInWork(); } }
  }
  return null;
}

const findJailedShellPathDenyReason = (rawCmd, jail, roots, preLex = null) =>
  withRealPathCache(() => findForbiddenShellPathReason(rawCmd, roots, buildShellGuardConfig(roots, { wsLabel: jail.ws }), 0, undefined, preLex));

export function findForbiddenWorkspaceShellPathReason(
  rawCmd, { hostRoot, workRoot = "", initialCwd = "", node = "", extraHostRoots = [], extraWorkRoots = [], extraRuntimeRoots = [], preLex = null, preRoots = null } = {}
) {
  if (typeof rawCmd !== "string" || !rawCmd || (!hostRoot && !preRoots)) return null;
  return withRealPathCache(() => {
    const effectiveWork = workRoot || path.join(hostRoot || preRoots.hostRoot, ".metafs", "nodes", node || "__unknown__", "work");
    const roots = preRoots || computeJailRoots({ ws: "workspace", node, shim: "readonly", host: hostRoot, work: effectiveWork });
    const guardCfg = buildShellGuardConfig(roots, { initialCwd, preserveInitialCwd: Boolean(initialCwd && (workRoot || node)), extraHostRoots, extraWorkRoots, extraRuntimeRoots, wsLabel: node });
    if (!workRoot && !node) {
      guardCfg.allowDirs = guardCfg.allowDirs.filter((p) => !p.includes("__unknown__"));
      guardCfg.workDirs = guardCfg.workDirs.filter((p) => !p.includes("__unknown__"));
      guardCfg.minWorkLen = 0; guardCfg.initialCwd = ""; guardCfg.preserveInitialCwd = false;
    }
    return findForbiddenShellPathReason(rawCmd, roots, guardCfg, 0, undefined, preLex);
  });
}

export const containsForbiddenWorkspaceShellPath = (rawCmd, opts = {}) => Boolean(findForbiddenWorkspaceShellPathReason(rawCmd, opts));

// 7. AGY Jail Subcommand Validator & Tool-Call Evaluator
function parseWsSubcmdArgs(subcmd, args, wsName) {
  const [valueFlags, boolFlags] = subcmd === "exec" ? [METAFS_EXEC_VALUE_FLAGS, METAFS_EXEC_BOOL_FLAGS]
    : subcmd === "env" ? [METAFS_ENV_VALUE_FLAGS, METAFS_COMMON_BOOL_FLAGS]
    : subcmd === "status" ? [METAFS_STATUS_VALUE_FLAGS, METAFS_COMMON_BOOL_FLAGS]
    : subcmd === "snap" ? [METAFS_SNAP_VALUE_FLAGS, METAFS_COMMON_BOOL_FLAGS]
    : subcmd === "log" ? [METAFS_LOG_VALUE_FLAGS, METAFS_COMMON_BOOL_FLAGS]
    : [new Set(), METAFS_COMMON_BOOL_FLAGS];
  let targetWs = null, gitShim = null, sepIdx = -1;
  for (let i = 0; i < args.length; i += 1) {
    const tok = args[i];
    if (tok === "--") { sepIdx = i; break; }
    if (tok.startsWith("-")) {
      const eq = tok.indexOf("="), flag = eq >= 0 ? tok.slice(0, eq) : tok;
      if (boolFlags.has(flag)) continue;
      if (valueFlags.has(flag)) {
        const val = eq >= 0 ? tok.slice(eq + 1) : args[++i];
        if (flag === "--git-shim") gitShim = val ?? "";
        if (flag === "--limit" && (!val || !/^[1-9]\d*$/.test(val) || Number(val) < 1 || Number(val) > 500)) {
          return { error: `MetaFS jail: invalid \`--limit\` value \`${val ?? "<missing>"}\` on \`metafs log\` — pass an integer between 1 and 500.` };
        }
        continue;
      }
      return { error: `MetaFS jail: unsupported flag \`${flag}\` on \`metafs ${subcmd}\` — run \`metafs help ${subcmd}\` or \`metafs ${subcmd} ${wsName}\` with supported CLI v2 flags.` };
    }
    if (targetWs === null) targetWs = tok;
    else return { error: `MetaFS jail: unexpected positional argument \`${tok}\` on \`metafs ${subcmd} ${targetWs}\` (remember \`--\` before the command on \`metafs exec ${wsName} -- <cmd>\`).` };
  }
  return { targetWs, gitShim, sepIdx };
}

function inspectTokens(tokens, jail, depth = 0) {
  if (!tokens?.length) return null;
  if (depth > 3) return jailDeny(`nested command depth exceeded on \`${fmtSnippet(tokens.join(" "))}\` (fail-closed) — invoke \`metafs exec ${jail.ws} -- <cmd>\` directly.`);
  const idx = peelCommandWrappers(tokens);
  if (idx >= tokens.length) return null;
  const cmd = tokens[idx];
  if (cmd === "eval" && /(?:^|\s|\/)metafs(?:\s|$)/.test(tokens.slice(idx + 1).join(" "))) return jailDeny(`blocked \`eval\` invoking \`metafs\` (\`${fmtSnippet(tokens.slice(idx).join(" "))}\`) — run \`metafs status|snap|exec ${jail.ws}\` directly without \`eval\`.`);
  const shellScript = getShellCommandArg(tokens, idx);
  if (shellScript !== null) return checkChainedMetafs(shellScript, jail, depth + 1);
  if (baseName(cmd) !== "metafs") return null;

  const subIdx = skipMetafsGlobalFlags(tokens, idx);
  if (subIdx >= tokens.length) return jailDeny(`blocked bare \`metafs\` invocation — run \`metafs status ${jail.ws} --json\` or \`metafs snap ${jail.ws} -m "<msg>" --json\`.`);
  const subcmd = tokens[subIdx];
  if (ALLOWED_METAFS_INFO_FLAGS.has(subcmd) || ALLOWED_METAFS_GLOBAL_SUBCMDS.has(subcmd)) return { allow: true };
  if (FORBIDDEN_METAFS_SUBCMDS.has(subcmd)) return jailDeny(`blocked \`metafs ${subcmd}\` (\`${fmtSnippet(tokens.slice(idx).join(" "))}\`) inside jailed workspace \`${jail.ws}\` — workers may only run \`metafs status|snap|exec|env ${jail.ws}\` (or \`metafs log ${jail.ws}\`) or read-only \`metafs ls|show|diff|refs|leases|ops\` (leave \`export\`/\`rm\`/\`restore\` to the coordinator).`);
  if (!ALLOWED_METAFS_WS_SUBCMDS.has(subcmd)) return jailDeny(`unknown or disallowed subcommand \`metafs ${subcmd}\` — allowed worker commands are \`metafs status|snap|exec|env ${jail.ws}\`, \`metafs log ${jail.ws}\`, and \`metafs ls|show|diff|refs|leases|ops\`.`);
  const subArgs = tokens.slice(subIdx + 1), parsed = parseWsSubcmdArgs(subcmd, subArgs, jail.ws);
  if (parsed.error) return { deny: parsed.error };
  if (parsed.targetWs !== jail.ws) return jailDeny(`\`metafs ${subcmd}\` targeted \`${parsed.targetWs || "<missing>"}\`, but this worker is restricted to \`${jail.ws}\` — run \`metafs ${subcmd} ${jail.ws} ...\` instead.`);
  if ((subcmd === "exec" || subcmd === "env") && jail.shim === "readonly" && parsed.gitShim === "off") return jailDeny(`blocked \`--git-shim=off\` downgrade on \`metafs ${subcmd} ${jail.ws}\` — use \`--git-shim=readonly\` and save checkpoints via \`metafs snap ${jail.ws} -m "<msg>" --json\`.`);
  if (subcmd !== "exec") return { allow: true };
  if (parsed.sepIdx < 0 || parsed.sepIdx + 1 >= subArgs.length) return jailDeny(`\`metafs exec ${jail.ws}\` is missing \`-- <cmd...>\` — run \`metafs exec ${jail.ws} --git-shim=${jail.shim} -- <cmd...>\`.`);
  const innerCheck = inspectTokens(subArgs.slice(parsed.sepIdx + 1), jail, depth + 1);
  return innerCheck?.deny ? innerCheck : { allow: true, isExec: true };
}

const hasOnlySafePassthroughRedirs = (seg, roots) => seg.redirs.every((r) => {
  if (r.dangling || typeof r.heredocBody === "string") return false;
  if (r.isFdDup) return true;
  const tv = r.target?.value;
  if (!r.target || r.target.hasExpansion || !tv || /[*?[\]{}]/.test(tv)) return false;
  if (tv === "/dev/null") return true;
  return path.isAbsolute(tv) && (isInside(tv, roots.workRoot) || isInside(tv, roots.workReal)) &&
    Boolean(resolveRealPathFollowingDangling(tv).real && isInsideResolved(resolveRealPathFollowingDangling(tv).real, roots.workReal));
});

const ZERO_FILE_FILTERS = wordSet("cat wc nl uniq sort cut");
const ONE_ARG_FILTERS = wordSet("jq grep egrep fgrep rg");
const LIGHTWEIGHT_READONLY_CMDS = wordSet("rg grep egrep fgrep ls ll la cat head tail wc stat file diff cmp pwd printenv which type dirname basename realpath readlink tree tr cut sort uniq nl fd echo printf true false");
const FIND_MUTATING_FLAGS = wordSet("-exec -execdir -ok -okdir -delete -fprint -fprint0 -fprintf -fls");

function isSimpleReadonlyPipeFilter(seg, roots) {
  if (!seg || seg.substitutions.length || !hasOnlySafePassthroughRedirs(seg, roots)) return false;
  const tokens = seg.tokens, idx = peelCommandWrappers(tokens);
  if (idx >= tokens.length || hasUnsafeWrapperOption(tokens, idx) || getShellCommandArg(tokens, idx) !== null) return false;
  const base = baseName(tokens[idx]), args = tokens.slice(idx + 1);
  if (base === "head" || base === "tail") {
    for (let i = 0; i < args.length; i += 1) { if ((args[i] === "-n" || args[i] === "-c") && i + 1 < args.length) i += 1; else if (!args[i].startsWith("-")) return false; }
    return true;
  }
  if (ZERO_FILE_FILTERS.has(base)) return args.every((a) => a === "-" || (a.startsWith("-") && !a.startsWith("-o") && !a.startsWith("--output") && !a.startsWith("--files0-from")));
  if (ONE_ARG_FILTERS.has(base)) return !args.some((a) => a === "-f" || a.startsWith("--file")) && args.filter((a) => !a.startsWith("-")).length <= 1;
  if (base === "sed") return args.some((a) => a === "-n" || a === "--quiet" || a === "--silent") && !args.some((a) => a.startsWith("-i") || a.startsWith("-f")) && args.filter((a) => !a.startsWith("-")).length <= 1;
  return base === "tr" && args.length >= 1 && args.length <= 4;
}

function isLightweightReadonlyLex(lex, jail) {
  if (!lex.ok || !lex.segments.length || lex.substitutions.length) return false;
  return lex.segments.every((seg) => {
    if (seg.redirs.length || seg.groupOpens.includes("(") || seg.groupCloses.includes("(") || seg.opAfter === "&" || !seg.tokens.length) return false;
    const tokens = seg.tokens, idx = peelCommandWrappers(tokens);
    if (hasUnsafeWrapperOption(tokens, idx)) return false;
    if (idx >= tokens.length) return baseName(tokens[tokens.length - 1]) === "env";
    if (getShellCommandArg(tokens, idx) !== null) return false;
    const base = baseName(tokens[idx]), cmdArgs = tokens.slice(idx + 1);
    return LIGHTWEIGHT_READONLY_CMDS.has(base) || (base === "env" && !cmdArgs.length) || (base === "git" && jail.shim === "readonly") ||
      (base === "find" && !cmdArgs.some((t) => FIND_MUTATING_FLAGS.has(t))) ||
      (base === "sed" && cmdArgs.some((t) => t === "-n" || t === "--quiet" || t === "--silent" || /^-[A-Za-z]*n[A-Za-z]*$/.test(t)) && !cmdArgs.some((t) => t.startsWith("-i") || t.startsWith("--in-place") || /^-[A-Za-z]*i/.test(t)));
  });
}

const isPureQuotedCatHeredocSubst = (subCmd) => {
  const subLex = lexShellCommand(subCmd), s = subLex.ok && subLex.segments.length === 1 && !subLex.substitutions.length ? subLex.segments[0] : null;
  return Boolean(s && s.tokens.length === 1 && s.tokens[0] === "cat" && s.redirs.length === 1 && typeof s.redirs[0].heredocBody === "string" && s.redirs[0].heredocQuoted === true);
};

function checkChainedMetafs(rawCmd, jail, depth = 0, preLex = null) {
  if (depth > 3) return jailDeny(`nested command depth exceeded on \`${fmtSnippet(rawCmd)}\` (fail-closed) — invoke \`metafs exec ${jail.ws} -- <cmd>\` directly.`);
  const lex = preLex || lexShellCommand(rawCmd);
  if (!lex.ok) return /(?:^|\s|\/|['"(])metafs(?:\s|$|['")])/.test(rawCmd) ? jailDeny(`could not parse \`metafs\` shell command (${lex.error}: \`${fmtSnippet(rawCmd)}\`) — fix quoting and invoke \`metafs status|snap|exec ${jail.ws}\` cleanly.`) : null;
  if (!lex.hasSpecialCmd && !lex.substitutions.length) return null;
  let hasExec = false;
  for (const seg of lex.segments) {
    if (!seg.hasSpecialCmd && !seg.substitutions.length) continue;
    for (const sub of seg.substitutions) { const sc = checkChainedMetafs(sub, jail, depth + 1); if (sc?.deny) return sc; if (sc?.isExec) hasExec = true; }
    if (!seg.hasSpecialCmd) continue;
    for (const hd of extractShellHeredocScripts(seg, seg.tokens, peelCommandWrappers(seg.tokens))) { const hc = checkChainedMetafs(hd, jail, depth + 1); if (hc?.deny) return hc; if (hc?.isExec) hasExec = true; }
    const check = inspectTokens(seg.tokens, jail, depth);
    if (check?.deny) return check;
    if (check?.isExec) hasExec = true;
  }
  return hasExec ? { isExec: true } : null;
}

export const evaluateJailToolCall = (toolName, args, jail, callerCwd = "") =>
  withRealPathCache(() => evaluateJailToolCallUncached(toolName, args, jail, callerCwd));

function evaluateJailToolCallUncached(toolName, args, jail, callerCwd = "") {
  if (!jail || jail.invalid === true) return { decision: "deny", reason: jail?.reason || "MetaFS jail: invalid jail state (fail-closed) — ask the coordinator to re-provision the workspace." };
  if (jail.missingWork === true) return { decision: "deny", reason: `MetaFS jail: workspace \`${jail.ws || "unknown"}\` work_path \`${jail.work || ""}\` no longer exists (fail-closed) — stop editing and notify the coordinator.` };

  const name = String(toolName || ""), a = args && typeof args === "object" && !Array.isArray(args) ? args : {}, roots = computeJailRoots(jail);
  const denyOut = (msg) => ({ decision: "deny", reason: `MetaFS jail: ${msg}` });
  if (/swarm|subagent|metafs/i.test(name) || name === "run_workflow") {
    return denyOut(`blocked orchestration/control-plane tool \`${name}\` inside jailed workspace \`${jail.ws}\` — work directly inside \`${roots.workRoot}/\`, run CLI checks via \`run_command\`, and snapshot with \`metafs snap ${jail.ws} -m "<msg>" --json\`.`);
  }
  if (name === "call_mcp_tool") {
    const sn = a.ServerName;
    return typeof sn === "string" && sn && !/metafs|agy-fast/i.test(sn) ? { decision: "allow" }
      : denyOut(`blocked \`call_mcp_tool\` targeting server \`${typeof sn === "string" ? sn : "<missing>"}\` (tool \`${typeof a.ToolName === "string" ? a.ToolName : "unknown"}\`) — use built-in file tools on \`${roots.workRoot}/\` and \`run_command\` instead.`);
  }

  if (READ_FILE_TOOLS.has(name) || WRITE_FILE_TOOLS.has(name)) {
    const writeMode = WRITE_FILE_TOOLS.has(name), overwrite = {};
    let changed = false, sawPathKey = false;
    for (const key of FILE_PATH_KEYS) {
      if (!(key in a) || a[key] === undefined) continue;
      if (typeof a[key] !== "string" || !a[key]) { if (writeMode) return denyOut(`empty or non-string \`${key}\` on \`${name}\` (fail-closed) — pass an absolute path under \`${roots.workRoot}/\`.`); continue; }
      sawPathKey = true;
      const res = evaluatePath(a[key], jail, roots, { writeMode, baseDir: roots.hostRoot });
      if (res.deny) return { decision: "deny", reason: res.deny };
      if (res.remapped) { overwrite[key] = res.remapped; changed = true; }
    }
    if (!writeMode) {
      for (const arrKey of FILE_PATH_ARRAY_KEYS) {
        if (!(arrKey in a) || a[arrKey] === undefined) continue;
        if (!Array.isArray(a[arrKey])) return denyOut(`\`${arrKey}\` on \`${name}\` must be an array of paths under \`${roots.workRoot}/\` (fail-closed).`);
        const cloned = [...a[arrKey]];
        let arrChanged = false;
        for (let i = 0; i < cloned.length; i += 1) {
          if (typeof cloned[i] !== "string" || !cloned[i]) return denyOut(`malformed entry at \`${arrKey}[${i}]\` on \`${name}\` — pass valid string paths under \`${roots.workRoot}/\`.`);
          const res = evaluatePath(cloned[i], jail, roots, { writeMode: false, baseDir: roots.hostRoot });
          if (res.deny) return { decision: "deny", reason: res.deny };
          if (res.remapped) { cloned[i] = res.remapped; arrChanged = true; }
        }
        if (arrChanged) { overwrite[arrKey] = cloned; changed = true; }
      }
    }
    if (writeMode && !sawPathKey) return denyOut(`missing target file path on \`${name}\` (fail-closed) — pass \`Path\` under \`${roots.workRoot}/\`.`);
    return changed ? { decision: "allow", overwrite } : { decision: "allow" };
  }

  if (/agy-fast/i.test(name)) {
    if (/run_checks/i.test(name)) return denyOut(`blocked \`${name}\` inside jailed workspace \`${jail.ws}\` — run builds and tests via \`run_command\` (auto-wrapped in \`metafs exec ${jail.ws}\`) instead.`);
    const isApplyEdits = /apply_edits/i.test(name);
    if (isApplyEdits && a.verify !== undefined && a.verify !== null && String(a.verify).trim() !== "") return denyOut(`blocked inline \`verify\` shell command (\`${fmtSnippet(a.verify)}\`) on \`${name}\` — omit \`verify\` and run verification via \`run_command\`.`);
    if (isApplyEdits && !Array.isArray(a.edits)) return denyOut(`\`${name}\` requires an array \`edits\` parameter targeting \`${roots.workRoot}/\` (fail-closed).`);
    for (const k of ["paths", "outlines", "lineRanges", "edits", "queries", "slices"]) if (a[k] !== undefined && !Array.isArray(a[k])) return denyOut(`\`${k}\` on \`${name}\` must be an array (fail-closed).`);
    if (a.cwd !== undefined && typeof a.cwd !== "string") return denyOut(`non-string \`cwd\` on \`${name}\` — pass \`cwd: "${roots.workRoot}"\`.`);

    const overwrite = {}, rawCwd = typeof a.cwd === "string" && a.cwd ? a.cwd : roots.hostRoot;
    let effectiveCwd = roots.workRoot;
    if (typeof a.cwd !== "string" || !a.cwd) overwrite.cwd = roots.workRoot;
    else {
      const cwdRes = evaluatePath(a.cwd, jail, roots, { writeMode: isApplyEdits, baseDir: roots.hostRoot });
      if (cwdRes.deny) return { decision: "deny", reason: cwdRes.deny };
      effectiveCwd = cwdRes.remapped ? (overwrite.cwd = cwdRes.remapped) : (cwdRes.effective || a.cwd);
    }
    for (const listKey of ["paths", "outlines", "lineRanges"]) {
      if (!Array.isArray(a[listKey])) continue;
      const cloned = structuredClone(a[listKey]);
      let changed = false;
      for (let i = 0; i < cloned.length; i += 1) {
        if (typeof cloned[i] !== "string") return denyOut(`non-string entry at \`${listKey}[${i}]\` on \`${name}\` (fail-closed).`);
        const m = listKey === "lineRanges" ? cloned[i].match(/^(.*?)(:\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*)$/) : null;
        const res = remapAgyFastPath(m ? m[1] : cloned[i], jail, roots, rawCwd, effectiveCwd, false);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) { cloned[i] = m ? `${res.remapped}${m[2]}` : res.remapped; changed = true; }
      }
      if (changed) overwrite[listKey] = cloned;
    }
    for (const [objKey, write] of [["edits", true], ["queries", false], ["slices", false]]) {
      if (!Array.isArray(a[objKey])) continue;
      const cloned = structuredClone(a[objKey]);
      let changed = false;
      for (const item of cloned) {
        if (!item || typeof item !== "object" || Array.isArray(item)) { if (write) return denyOut(`malformed entry in \`edits\` on \`${name}\` — each edit needs \`path\` inside \`${roots.workRoot}/\`.`); continue; }
        if (objKey === "queries" && item.type === "git" && typeof item.pattern === "string") {
          if (/(?:^|\s)(?:-C|--git-dir|--work-tree)(?:=|\s|$)/.test(item.pattern)) return denyOut(`blocked \`git\` repo-override flag in query \`${fmtSnippet(item.pattern)}\` — omit \`-C\`/\`--git-dir\`/\`--work-tree\` and run git queries via \`run_command\`.`);
          const pathDeny = findJailedShellPathDenyReason(item.pattern, jail, roots);
          if (pathDeny) return { decision: "deny", reason: pathDeny };
        }
        if (typeof item.path !== "string" || !item.path) { if (write) return denyOut(`malformed entry in \`edits\` on \`${name}\` — each edit needs \`path\` inside \`${roots.workRoot}/\`.`); continue; }
        const res = remapAgyFastPath(item.path, jail, roots, rawCwd, effectiveCwd, write);
        if (res.deny) return { decision: "deny", reason: res.deny };
        if (res.remapped) { item.path = res.remapped; changed = true; }
      }
      if (changed) overwrite[objKey] = cloned;
    }
    return Object.keys(overwrite).length ? { decision: "allow", overwrite } : { decision: "allow" };
  }

  if (SHELL_TOOLS.has(name)) {
    const cmdKey = SHELL_CMD_KEYS.find((k) => k in a && a[k] !== undefined) || "CommandLine";
    if (cmdKey in a && a[cmdKey] !== undefined && typeof a[cmdKey] !== "string") return denyOut(`non-string \`${cmdKey}\` on \`${name}\` (fail-closed) — pass a shell command string.`);
    const rawCmd = typeof a[cmdKey] === "string" ? a[cmdKey] : "";
    if (!rawCmd.trim()) return { decision: "allow" };
    const lex = lexShellCommand(rawCmd);
    const worktreeIntercept = detectWorktreeIntercept("run_command", { CommandLine: rawCmd }, "", lex);
    if (worktreeIntercept) return { decision: "deny", reason: worktreeIntercept.reason };
    const gitInitMatch = findGitInitMatch(rawCmd, {
      baseDir: roots.workRoot, workDir: roots.workRoot, preLex: lex,
      forbiddenRoots: [roots.workRoot, roots.workReal, roots.hostRoot, roots.hostReal, roots.hostMetafsRoot, roots.hostMetafsReal, roots.metafsHome, roots.metafsHomeReal, roots.nodesDirReal],
    });
    if (gitInitMatch) return { decision: "deny", reason: formatGitInitDenyReason(gitInitMatch, jail.ws) };
    const pathDeny = findJailedShellPathDenyReason(rawCmd, jail, roots, lex);
    if (pathDeny) return { decision: "deny", reason: pathDeny };

    const callerReal = typeof callerCwd === "string" && callerCwd.trim() ? safeRealOrResolved(callerCwd.trim()) : "";
    const needsHostCd = Boolean(callerReal && callerReal !== roots.hostReal && callerReal !== roots.workReal);
    const cdPrefix = needsHostCd ? `cd ${shellSingleQuote(roots.hostReal)} && ` : "";
    const chainedCheck = checkChainedMetafs(rawCmd, jail, 0, lex);
    if (chainedCheck?.deny) return { decision: "deny", reason: chainedCheck.deny };

    if (lex.ok && lex.hasSpecialCmd && lex.segments.length && (!lex.substitutions.length || lex.substitutions.every(isPureQuotedCatHeredocSubst))) {
      let sawAllow = false, allDirectSafe = true, inMetafsPipeline = false;
      for (const seg of lex.segments) {
        if (seg.opAfter === "&") { allDirectSafe = false; break; }
        const check = seg.hasSpecialCmd ? inspectTokens(seg.tokens, jail, 0) : null;
        if (check?.allow === true && hasOnlySafePassthroughRedirs(seg, roots)) { sawAllow = true; inMetafsPipeline = seg.opAfter === "|" || seg.opAfter === "|&"; }
        else if ((seg.opBefore === "|" || seg.opBefore === "|&") && inMetafsPipeline && isSimpleReadonlyPipeFilter(seg, roots)) inMetafsPipeline = seg.opAfter === "|" || seg.opAfter === "|&";
        else { allDirectSafe = false; break; }
      }
      if (sawAllow && allDirectSafe) {
        if (!needsHostCd) return { decision: "allow" };
        const hasLooseOp = lex.segments.some((s) => s.opBefore === ";" || s.opBefore === ";;" || s.opBefore === "||" || s.opBefore === "\n");
        return { decision: "allow", overwrite: { [cmdKey]: hasLooseOp ? `cd ${shellSingleQuote(roots.hostReal)} && {\n${rawCmd}\n}` : `${cdPrefix}${rawCmd}` } };
      }
    }
    const noSlotFlag = Boolean(chainedCheck?.isExec) || isLightweightReadonlyLex(lex, jail) ? " --no-slot" : "";
    return { decision: "allow", overwrite: { [cmdKey]: `${cdPrefix}metafs exec ${jail.ws}${noSlotFlag} --git-shim=${jail.shim} -- sh -c ${shellSingleQuote(rawCmd)}` } };
  }
  return { decision: "allow" };
}

// 8. Unified SessionStart, SubagentStart & PreToolUse Engines (AGY + Claude Code + Codex)
function hasLiveMetafsStateDb(hostRoot) {
  if (!hostRoot) return false;
  try {
    const st = fs.statSync(path.join(hostRoot, ".metafs", "state.db"));
    return st.isFile() && st.size >= 100;
  } catch { return false; }
}

function formatWorkspaceTrajectoryLines(wsTarget, hostRoot, gitShim) {
  if (!wsTarget || !hasLiveMetafsStateDb(hostRoot)) return [];
  const shimEnv = typeof gitShim === "string" && gitShim ? { METAFS_GIT_SHIM_MODE: gitShim } : null;
  const stRes = runMetafsJsonSync(["status", wsTarget], hostRoot, 1500, shimEnv);
  const here = stRes.ok ? stRes.json?.data?.here : null;
  if (!here || typeof here !== "object") return [];
  const shortDig = shortStateDigest(here.state_digest);
  const shortSeeds = shortSeedsDigest(here.seeds_digest);
  const lines = [];
  if (Array.isArray(here.verified_commands) && here.verified_commands.length > 0) {
    lines.push(
      `[metafs] Verified at state_digest=${shortDig}, seeds_digest=${shortSeeds}: ${here.verified_commands.map((c) => `\`${c}\``).join(", ")} — skip ONLY exact matching command(s) while workspace files, local seeds, \`--git-shim\`, and OS env/toolchain remain unchanged (re-check \`metafs status\` if anything changed).`
    );
  }
  if (Array.isArray(here.failed_at_digest) && here.failed_at_digest.length > 0) {
    const failed = here.failed_at_digest
      .map((f) => `\`${f.cmd_preview}\` (${f.fail_count ?? 1}x${typeof f.last_exit_code === "number" ? `, exit=${f.last_exit_code}` : typeof f.last_term_signal === "number" ? `, sig=${f.last_term_signal}` : ""})`)
      .join(", ");
    lines.push(`[metafs] Failed at state_digest ${shortDig}: ${failed} — already failed at unchanged digest — mutate files/flags before retrying.`);
  }
  const heavyPriors = Array.isArray(here.cost_priors) ? here.cost_priors.filter((p) => p && Number(p.max_proc_rss_mb) > 900) : [];
  if (heavyPriors.length > 0) {
    const priors = heavyPriors
      .map((p) => `\`${p.cmd_preview}\` (peak_rss=${p.max_proc_rss_mb}MB -> recommend --jobs <=${p.recommended_max_jobs})`)
      .join(", ");
    lines.push(`[metafs] Workload cost priors: ${priors} (cap \`--jobs\` to avoid OOM/thrashing).`);
  }
  return lines;
}

function extractPooledMetafsExecTargets(lex, fallbackShim = null) {
  if (!lex?.ok || (!lex.hasSpecialCmd && !lex.substitutions?.length)) return [];
  const out = [];
  const visit = (curLex, depth) => {
    if (!curLex?.ok || depth > 3) return;
    for (const seg of curLex.segments) {
      for (const sub of seg.substitutions) visit(lexShellCommand(sub), depth + 1);
      if (!seg.hasSpecialCmd) continue;
      const tokens = seg.tokens, cmdIdx = peelCommandWrappers(tokens);
      if (cmdIdx >= tokens.length) continue;
      const shellScript = getShellCommandArg(tokens, cmdIdx);
      if (shellScript !== null && baseName(tokens[cmdIdx]) !== "metafs") {
        visit(lexShellCommand(shellScript), depth + 1);
        continue;
      }
      if (baseName(tokens[cmdIdx]) !== "metafs") continue;
      const subIdx = skipMetafsGlobalFlags(tokens, cmdIdx);
      if (tokens[subIdx] !== "exec") continue;
      const preSubFlags = tokens.slice(cmdIdx + 1, subIdx), subArgs = tokens.slice(subIdx + 1);
      const sepIdx = subArgs.indexOf("--");
      if (sepIdx < 0 || sepIdx + 1 >= subArgs.length) continue;
      const headFlags = [...preSubFlags, ...subArgs.slice(0, sepIdx)];
      if (headFlags.includes("--no-slot") || headFlags.includes("--dry-run")) continue;
      const parsed = parseWsSubcmdArgs("exec", subArgs, "<ws>");
      if (!parsed.targetWs) continue;
      const effShim = parsed.gitShim === "readonly" || parsed.gitShim === "off" ? parsed.gitShim : fallbackShim;
      const childArgv = subArgs.slice(sepIdx + 1), argvs = [childArgv];
      const innerIdx = peelCommandWrappers(childArgv);
      const innerScript = innerIdx < childArgv.length ? getShellCommandArg(childArgv, innerIdx) : null;
      if (innerScript !== null) {
        const innerLex = lexShellCommand(innerScript);
        if (innerLex.ok && innerLex.segments.length === 1 && innerLex.segments[0].tokens.length > 0) {
          argvs.push(innerLex.segments[0].tokens);
        }
      }
      out.push({ wsTarget: parsed.targetWs, argvs, shims: [effShim] });
    }
  };
  visit(lex, 0);
  return out;
}

function extractDirectWorkspacePooledTarget(wsTarget, rawCmd, lex) {
  if (!wsTarget || !lex?.ok || !lex.segments.length || isLightweightReadonlyLex(lex, { shim: "readonly" })) return null;
  const argvs = [];
  for (const seg of lex.segments) {
    if (!seg.tokens.length) continue;
    const cmdIdx = peelCommandWrappers(seg.tokens);
    if (cmdIdx >= seg.tokens.length || baseName(seg.tokens[cmdIdx]) === "metafs") continue;
    argvs.push(seg.tokens.slice(cmdIdx));
    if (cmdIdx > 0) argvs.push(seg.tokens);
  }
  if (!argvs.length) return null;
  const trimmed = rawCmd.trim();
  if (trimmed) argvs.push(["sh", "-c", trimmed]);
  const envShim = process.env.METAFS_GIT_SHIM_MODE;
  const shims = envShim === "readonly" || envShim === "off" ? [envShim] : ["readonly", "off"];
  return { wsTarget, argvs, shims };
}

function findZeroProgressRetryAdvisory(hostRoot, targets) {
  if (!targets.length || !hasLiveMetafsStateDb(hostRoot)) return null;
  const statusByKey = new Map();
  for (const t of targets) {
    if (!t.wsTarget) continue;
    const shims = Array.isArray(t.shims) && t.shims.length ? t.shims : [null];
    for (const shim of shims) {
      const cacheKey = `${t.wsTarget}\0${shim ?? ""}`;
      let stRes = statusByKey.get(cacheKey);
      if (stRes === undefined) {
        stRes = runMetafsJsonSync(["status", t.wsTarget], hostRoot, 1500, { METAFS_GIT_SHIM_MODE: shim ?? "" });
        statusByKey.set(cacheKey, stRes);
      }
      const data = stRes?.ok ? stRes.json?.data : null;
      const here = data?.here;
      const failedList = Array.isArray(here?.failed_at_digest) ? here.failed_at_digest : [];
      if (!failedList.length) continue;
      const activeShim = here?.git_shim || shim || "off";
      const candIds = new Set(), candPreviews = new Set();
      for (const argv of t.argvs) {
        if (!Array.isArray(argv) || !argv.length) continue;
        candIds.add(computeCommandId(argv));
        candIds.add(computeScopedCommandId(activeShim, argv));
        candPreviews.add(sanitizeCommandPreview(argv));
      }
      const hit = failedList.find((f) => f && ((f.cmd_id && candIds.has(f.cmd_id)) || (f.cmd_preview && candPreviews.has(f.cmd_preview))));
      if (hit) {
        const wsLabel = data?.name || t.wsTarget;
        const shortDig = shortStateDigest(here.state_digest);
        const exitInfo = typeof hit.last_exit_code === "number" ? ` (exit=${hit.last_exit_code})`
          : typeof hit.last_term_signal === "number" ? ` (sig=${hit.last_term_signal})` : "";
        return `[metafs] ZERO_PROGRESS_RETRY WARNING: command \`${hit.cmd_preview}\` already failed ${hit.fail_count ?? 1}x${exitInfo} at unchanged state_digest \`${shortDig}\`; mutate files/flags or inspect \`metafs log ${wsLabel} --json\` before retrying.`;
      }
    }
  }
  return null;
}

function formatWorkspaceRuleLine(harness = "agy") {
  return harness === "claude"
    ? "[metafs] Follow skill `metafs-workspace`: never run `git init` in work/, never touch `<repo>/.metafs/` internals, and prefer CLI/env binding overrides over editing tracked files."
    : "[metafs] Load skill `metafs-workspace` before starting servers/builds or mutating files; never run `git init` in work/.";
}

function formatInsideWorkspaceContext(harness = "agy", targetDir = "") {
  const nodeId = process.env.METAFS_NODE_ID, slot = process.env.METAFS_SLOT || "null", ns = process.env.METAFS_NAMESPACE || "n/a";
  const portBase = process.env.METAFS_PORT_BASE || "", portStride = process.env.METAFS_PORT_STRIDE || "", bindingsFile = process.env.METAFS_BINDINGS_FILE || "";
  let portsSummary = "";
  if (bindingsFile && pathExistsSafe(bindingsFile)) {
    try {
      const b = parseJsonSafe(fs.readFileSync(bindingsFile, "utf8"));
      const entries = b?.ports && typeof b.ports === "object" ? Object.entries(b.ports) : [];
      if (entries.length) portsSummary = ` ports=[${entries.map(([k, v]) => `${k}:${v?.value ?? v}`).join(",")}]`;
    } catch { /* ignore */ }
  }
  const rangeStr = portBase && portStride ? ` port_range=${portBase}..${Number(portBase) + Number(portStride) - 1}` : "";
  const hostRoot = findHostRepoRootFromWorkspace(targetDir || process.env.METAFS_WORK_DIR || process.cwd(), bindingsFile);
  const wsTarget = nodeId ? `id:${nodeId}` : (process.env.METAFS_NODE_NAME || "").trim();
  const effShim = process.env.METAFS_GIT_SHIM_MODE || "readonly";
  const trajLines = formatWorkspaceTrajectoryLines(wsTarget, hostRoot, effShim);
  return [
    `[metafs] Active isolated workspace: node=${nodeId} slot=${slot} ns=${ns}${rangeStr}${portsSummary}`,
    bindingsFile ? `[metafs] Bindings file (0444): ${bindingsFile}` : null,
    ...trajLines,
    formatWorkspaceRuleLine(harness),
  ].filter(Boolean).join("\n");
}

export function buildSessionContext(targetDir, { harness = "agy" } = {}) {
  if (process.env.METAFS_NODE_ID) return formatInsideWorkspaceContext(harness, targetDir);
  if (!targetDir) return null;
  const inferredWs = inferWorkspaceFromCwd(targetDir);
  if (inferredWs) {
    const effShim = process.env.METAFS_GIT_SHIM_MODE || "readonly";
    return [
      `[metafs] Active isolated workspace (inferred from cwd): node=${inferredWs.nodeId} work_path=${inferredWs.ownWorkReal}`,
      ...formatWorkspaceTrajectoryLines(`id:${inferredWs.nodeId}`, inferredWs.hostRoot, effShim),
      formatWorkspaceRuleLine(harness),
    ].join("\n");
  }
  const probe = isMetaFsRepoSync(targetDir);
  if (!probe.initialized) return null;

  const workspaces = Array.isArray(probe.lsRes?.json?.data?.workspaces) ? probe.lsRes.json.data.workspaces : [];
  let activeLeasesCount = 0, activeLocksCount = 0, blockingOpsCount = 0;
  if (workspaces.length > 0) {
    const leasesRes = runMetafsJsonSync(["leases"], probe.gitRoot, 1500);
    const opsRes = runMetafsJsonSync(["ops"], probe.gitRoot, 1500);
    const isLive = (l) => l && (l.alive_status === "alive" || l.alive_status === "indeterminate");
    const leases = Array.isArray(leasesRes.json?.data?.leases) ? leasesRes.json.data.leases : [];
    const locks = Array.isArray(leasesRes.json?.data?.resource_locks) ? leasesRes.json.data.resource_locks : [];
    const ops = Array.isArray(opsRes.json?.data?.ops) ? opsRes.json.data.ops : [];
    activeLeasesCount = leases.filter(isLive).length;
    activeLocksCount = locks.filter(isLive).length;
    blockingOpsCount = ops.filter((o) => o && (o.status === "needs_doctor" || o.status === "in_progress" || o.status === "pending")).length;
  }
  const wsSummary = workspaces.length === 0
    ? "none"
    : workspaces.slice(0, 8).map((w) => `${w.name}(slot=${w.slot ?? "-"},state=${w.state})`).join(", ") +
      (workspaces.length > 8 ? ` (+${workspaces.length - 8} more)` : "");
  const swarmRule = harness === "claude"
    ? "[metafs] Parallel workspace rule: NEVER use `git worktree add`, `EnterWorktree`, or `Agent(isolation: \"worktree\")`. Use MCP tool `metafs_prepare_worker` (or `metafs create <name> --from host`) and run builds via `metafs exec <ws> --git-shim=readonly -- <cmd>` (see skill `metafs-swarm`)."
    : '[metafs] Parallel/swarm rule: NEVER use `git worktree add` or `swarm(workspace: "share"|"branch")`. Call `metafs_prepare_worker` + spawn with `workspace: "inherit"` (load skill `metafs-swarm`).';
  return [
    `[metafs] Repo initialized (${probe.gitRoot}): workspaces=${workspaces.length} [${wsSummary}], active_leases=${activeLeasesCount}, active_locks=${activeLocksCount}, blocking_ops=${blockingOpsCount}`,
    blockingOpsCount > 0 ? `[metafs] WARNING: ${blockingOpsCount} blocking op(s) present; inspect via metafs_overview or run \`metafs sys doctor --repair\`.` : null,
    swarmRule,
  ].filter(Boolean).join("\n");
}

export function buildSubagentContext(targetDir) {
  const childForkLine = "[metafs] You may fork helper child workspaces via `metafs create <child> --from <my-ws>` directly from work/ and remove them before finishing.";
  if (process.env.METAFS_NODE_ID) return `${formatInsideWorkspaceContext("claude", targetDir)}\n${childForkLine}`;
  const dir = targetDir || process.cwd();
  const inferredWs = inferWorkspaceFromCwd(dir);
  if (inferredWs) {
    const effShim = process.env.METAFS_GIT_SHIM_MODE || "readonly";
    return [
      `[metafs] Active isolated workspace (inferred from cwd): node=${inferredWs.nodeId} work_path=${inferredWs.ownWorkReal}`,
      ...formatWorkspaceTrajectoryLines(`id:${inferredWs.nodeId}`, inferredWs.hostRoot, effShim),
      "[metafs] Stay strictly inside your assigned `work_path`; never edit the host repo or sibling workspaces, never run `git init` in `work/`, run builds/tests via `metafs exec <ws> --git-shim=readonly -- <cmd>`, and checkpoint via `metafs snap <ws> -m \"<msg>\" --json`.",
      childForkLine,
    ].join("\n");
  }
  const probe = isMetaFsRepoSync(dir, { fast: true });
  if (!probe.initialized) return null;
  return [
    `[metafs] Repo initialized (${probe.gitRoot}): stay strictly inside your assigned \`work_path\` (<repo>/.metafs/nodes/<id>/work); do not edit the host repo or sibling workspaces.`,
    "[metafs] Never run `git init` in `work/` or use `git worktree` / `EnterWorktree`. Run builds/tests via `metafs exec <ws> --git-shim=readonly -- <cmd>` and checkpoint via `metafs snap <ws> -m \"<msg>\" --json`.",
  ].join("\n");
}

function extractWriteTargetPaths(args) {
  if (!args || typeof args !== "object") return [];
  const targets = [];
  for (const key of ["file_path", "path", "Path", "TargetFile", "AbsolutePath", "notebook_path", "NotebookPath"]) {
    if (typeof args[key] === "string" && args[key].trim()) targets.push(args[key].trim());
  }
  if (Array.isArray(args.edits)) {
    for (const edit of args.edits) {
      if (edit && typeof edit === "object") {
        for (const key of ["file_path", "path", "Path"]) {
          if (typeof edit[key] === "string" && edit[key].trim()) targets.push(edit[key].trim());
        }
      }
    }
  }
  return [...new Set(targets)];
}

function findEnclosingMetafsDir(targetPath) {
  for (let cur = path.resolve(targetPath), parent; ; cur = parent) {
    if (path.basename(cur) === ".metafs" && pathExistsSafe(path.join(cur, "state.db"))) return cur;
    if ((parent = path.dirname(cur)) === cur) return null;
  }
}

function isHostWritableMetafsRel(rel) {
  if (!rel || rel.startsWith("..") || path.isAbsolute(rel)) return false;
  if (rel === "config.json") return true;
  const parts = rel.split(path.sep).filter(Boolean);
  return parts.length >= 3 && parts[0] === "nodes" && parts[1] !== "." && parts[1] !== ".." && parts[2] === "work";
}

function resolveUnjailedWorkspaceRoots(baseDir, nodeId, inferredWs = null) {
  const bindingsFile = process.env.METAFS_BINDINGS_FILE || "";
  const hostRoot = inferredWs?.hostRoot || findHostRepoRootFromWorkspace(baseDir, bindingsFile);
  if (!hostRoot) return null;
  const envWork = process.env.METAFS_NODE_ID && process.env.METAFS_WORK_DIR ? process.env.METAFS_WORK_DIR.trim() : "";
  const work = envWork ? path.resolve(envWork)
    : inferredWs?.ownWorkLex || path.join(hostRoot, ".metafs", "nodes", nodeId || "__unknown__", "work");
  return computeJailRoots({ ws: nodeId || "workspace", node: nodeId, shim: "readonly", host: hostRoot, work }, { baseDir, bindingsFile });
}

export function evaluatePreToolUse(
  { harness = "agy", toolName = "", args = {}, cwd = "", workspacePaths = [], conversationId = "", transcriptPath = "" } = {},
  metaOut = null
) {
  const setMeta = (m) => { if (metaOut && typeof metaOut === "object") Object.assign(metaOut, m); };
  const name = String(toolName || "");
  const a = args && typeof args === "object" && !Array.isArray(args) ? args : {};
  const fallbackDir = Array.isArray(workspacePaths) && workspacePaths[0] ? workspacePaths[0] : "";
  const targetDir = cwd || fallbackDir || (harness === "claude" ? process.cwd() : "");

  const wantAdvisory = harness === "claude" || Boolean(metaOut && typeof metaOut === "object");
  const attachAdvisory = (res, hostRoot, targets) => {
    if (!wantAdvisory || res.decision !== "allow" || !targets.length) return res;
    const advisory = findZeroProgressRetryAdvisory(hostRoot, targets);
    if (advisory) {
      res.advisory = advisory;
      setMeta({ advisory });
    }
    return res;
  };

  if (harness === "agy") {
    const jail = resolveConversationJail(conversationId, transcriptPath);
    if (jail) {
      let res;
      try { res = evaluateJailToolCall(name, a, jail, targetDir); }
      catch { res = { decision: "deny", reason: "MetaFS jail: internal guard error (fail-closed)." }; }
      setMeta({ jailed: true, jailWs: jail.ws || "" });
      if (wantAdvisory && res.decision === "allow" && SHELL_TOOLS.has(name) && !jail.invalid && !jail.missingWork) {
        const cmdKey = SHELL_CMD_KEYS.find((k) => k in a && a[k] !== undefined) || "CommandLine";
        const effCmd = res.overwrite?.[cmdKey] ?? extractShellCommand(a);
        if (effCmd && hasLiveMetafsStateDb(jail.host)) {
          attachAdvisory(res, jail.host, extractPooledMetafsExecTargets(lexShellCommand(effCmd), jail.shim));
        }
      }
      return res;
    }
  }

  return withRealPathCache(() => {
    const inferredWs = process.env.METAFS_NODE_ID ? null : inferWorkspaceFromCwd(targetDir);
    const inWorkspaceMode = Boolean(process.env.METAFS_NODE_ID || inferredWs);
    const isShell = SHELL_TOOLS.has(name), isWrite = WRITE_FILE_TOOLS.has(name);
    const rawCmd = isShell ? extractShellCommand(a) : "";
    const preLex = rawCmd ? lexShellCommand(rawCmd) : null;

    const intercept = detectWorktreeIntercept(name, a, targetDir, preLex);
    if (intercept) {
      const cands = [targetDir, ...(Array.isArray(intercept.targetDirs) ? intercept.targetDirs.map((d) => (targetDir ? path.resolve(targetDir, d) : path.resolve(d))) : [])].filter(Boolean);
      const initialized = inWorkspaceMode || cands.some((d) => isMetaFsRepoSync(d, { fast: true }).initialized);
      setMeta({ matched: intercept.kind, initialized });
      if (initialized) return { decision: "deny", reason: intercept.reason };
    } else {
      setMeta({ matched: null, initialized: false });
    }

    if (inWorkspaceMode) {
      const nodeId = process.env.METAFS_NODE_ID || inferredWs?.nodeId || "";
      const baseDir = targetDir || process.cwd();
      const wsRoots = resolveUnjailedWorkspaceRoots(baseDir, nodeId, inferredWs);
      const hasKnownWork = Boolean((process.env.METAFS_NODE_ID && process.env.METAFS_WORK_DIR?.trim()) || inferredWs || nodeId);
      const workDisplay = (hasKnownWork && (wsRoots?.workRoot || wsRoots?.workReal)) || baseDir;

      if (isShell && rawCmd) {
        const metafsHome = path.resolve(process.env.METAFS_HOME || path.join(os.homedir(), ".metafs"));
        const forbiddenRoots = wsRoots
          ? [wsRoots.hostRoot, wsRoots.hostReal, wsRoots.hostMetafsRoot, wsRoots.hostMetafsReal, ...(hasKnownWork ? [wsRoots.workRoot, wsRoots.workReal, ...wsRoots.extraWorkRoots] : []), ...wsRoots.extraHostRoots, metafsHome]
          : [baseDir, metafsHome];
        const gitInitMatch = findGitInitMatch(rawCmd, { baseDir, workDir: workDisplay, forbiddenRoots, preLex });
        if (gitInitMatch) return { decision: "deny", reason: formatGitInitDenyReason(gitInitMatch, "<ws>") };
        const outerWriteDeny = findOuterMetafsExecHostWriteReason(rawCmd, baseDir, preLex);
        if (outerWriteDeny) return { decision: "deny", reason: outerWriteDeny };
        if (wsRoots) {
          const pathDeny = findForbiddenWorkspaceShellPathReason(rawCmd, {
            hostRoot: wsRoots.hostRoot, workRoot: hasKnownWork ? workDisplay : "", initialCwd: baseDir, node: nodeId,
            extraHostRoots: wsRoots.extraHostRoots, extraWorkRoots: hasKnownWork ? wsRoots.extraWorkRoots : [],
            extraRuntimeRoots: wsRoots.extraRuntimeRoots, preLex, preRoots: hasKnownWork ? wsRoots : null,
          });
          if (pathDeny) return { decision: "deny", reason: pathDeny };
        }
        if (wantAdvisory && wsRoots && hasLiveMetafsStateDb(wsRoots.hostRoot)) {
          const explicitTargets = extractPooledMetafsExecTargets(preLex);
          const directTarget = !explicitTargets.length && nodeId ? extractDirectWorkspacePooledTarget(`id:${nodeId}`, rawCmd, preLex) : null;
          return attachAdvisory({ decision: "allow" }, wsRoots.hostRoot, explicitTargets.length ? explicitTargets : (directTarget ? [directTarget] : []));
        }
      } else if (isWrite) {
        const rawPaths = extractWriteTargetPaths(a);
        const homeOnlyRoots = wsRoots || (() => {
          const mh = path.resolve(process.env.METAFS_HOME || path.join(os.homedir(), ".metafs"));
          return { metafsHome: mh, metafsHomeReal: safeRealOrResolved(mh) };
        })();
        for (const rawPath of rawPaths) {
          if (!wsRoots) {
            const lexAbs = path.resolve(baseDir, rawPath), absRes = resolveRealPathFollowingDangling(lexAbs);
            if (!absRes.ok) return { decision: "deny", reason: absRes.deny };
            if (isProtectedHomeDb(lexAbs, absRes.real, homeOnlyRoots)) {
              return { decision: "deny", reason: `MetaFS workspace guardrail: blocked \`${name}\` on MetaFS database \`${fmtSnippet(rawPath)}\` — query workspace state via \`metafs status <ws> --json\` instead.` };
            }
            continue;
          }
          const ev = evaluatePath(rawPath, { ws: nodeId || "workspace", node: nodeId }, wsRoots, {
            writeMode: true, baseDir, remapHost: false, blockExternalWrites: false, toolLabel: name,
          });
          if (ev.deny) return { decision: "deny", reason: ev.deny };
        }
      }
      return { decision: "allow" };
    }

    if (isShell || isWrite) {
      const probe = targetDir ? isMetaFsRepoSync(targetDir, { fast: true }) : { initialized: false, gitRoot: null };
      const gitRoot = probe.initialized ? probe.gitRoot : null;
      const baseDir = targetDir || gitRoot || process.cwd();
      if (isShell && rawCmd) {
        const hostRoots = gitRoot ? [gitRoot, safeRealOrResolved(gitRoot)] : [];
        const gitInitMatch = findGitInitMatch(rawCmd, { hostOnlyWorkTargets: true, baseDir, hostRoots, preLex });
        if (gitInitMatch) return { decision: "deny", reason: formatGitInitDenyReason(gitInitMatch, "<ws>") };
        const outerWriteDeny = findOuterMetafsExecHostWriteReason(rawCmd, baseDir, preLex);
        if (outerWriteDeny) {
          setMeta({ matched: "outer_metafs_exec_host_write", initialized: true });
          return { decision: "deny", reason: outerWriteDeny };
        }
        if (wantAdvisory && gitRoot) {
          const explicitTargets = extractPooledMetafsExecTargets(preLex);
          if (explicitTargets.length) return attachAdvisory({ decision: "allow" }, gitRoot, explicitTargets);
        }
      } else if (isWrite) {
        const rawPaths = extractWriteTargetPaths(a);
        if (rawPaths.length) {
          const mh = path.resolve(process.env.METAFS_HOME || path.join(os.homedir(), ".metafs"));
          const homeRoots = { metafsHome: mh, metafsHomeReal: safeRealOrResolved(mh) };
          const hostReal = gitRoot ? safeRealOrResolved(gitRoot) : null;
          for (const rawPath of rawPaths) {
            const lexAbs = path.resolve(baseDir, rawPath), absRes = resolveRealPathFollowingDangling(lexAbs);
            if (!absRes.ok) return { decision: "deny", reason: absRes.deny || `MetaFS guardrail: invalid target path \`${fmtSnippet(rawPath)}\` (fail-closed).` };
            const absReal = absRes.real;
            if (isProtectedHomeDb(lexAbs, absReal, homeRoots)) {
              return { decision: "deny", reason: `MetaFS guardrail: blocked \`${name}\` on MetaFS database \`${fmtSnippet(rawPath)}\` — never modify \`state.db\`/\`resources.db\` directly; use \`metafs\` CLI subcommands (\`metafs ls\`, \`metafs sys doctor --repair\`).` };
            }
            const mLex = findEnclosingMetafsDir(lexAbs) || (gitRoot ? path.join(gitRoot, ".metafs") : null);
            const mReal = findEnclosingMetafsDir(absReal) || (hostReal ? path.join(hostReal, ".metafs") : mLex ? safeRealOrResolved(mLex) : null);
            const inLex = Boolean(mLex && isInsideResolved(lexAbs, mLex) && pathExistsSafe(path.join(mLex, "state.db")));
            const inReal = Boolean(mReal && isInsideResolved(absReal, mReal) && pathExistsSafe(path.join(mReal, "state.db")));
            if ((inLex && !isHostWritableMetafsRel(path.relative(mLex, lexAbs))) || (inReal && !isHostWritableMetafsRel(path.relative(mReal, absReal)))) {
              const cfgHint = path.join(mLex || mReal, "config.json");
              return { decision: "deny", reason: `MetaFS guardrail: blocked \`${name}\` on internal control-plane path \`${fmtSnippet(rawPath)}\` — only \`${cfgHint}\` or workspace \`nodes/<id>/work/...\` files may be edited directly; use \`metafs\` CLI subcommands to manage state.` };
            }
          }
        }
      }
    }
    return { decision: "allow" };
  });
}
