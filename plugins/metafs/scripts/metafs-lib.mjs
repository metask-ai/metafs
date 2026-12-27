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
  hostRoot,
  workPath,
  bindings,
  ownerScope,
  doneCriteria,
  gitShim = "readonly",
  metafsBin = "metafs",
}) {
  const shimFlag = gitShim === "off" ? "--git-shim=off" : "--git-shim=readonly";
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
