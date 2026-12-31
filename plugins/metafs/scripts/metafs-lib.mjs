import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFile, execFileSync } from "node:child_process";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const wordSet = (s) => new Set(s.trim().split(/\s+/).filter(Boolean));
const fmtSnippet = (s, max = 96) => {
  const clean = String(s ?? "").replace(/\s+/g, " ").trim();
  return clean.length > max ? `${clean.slice(0, max - 3)}...` : clean;
};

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
  if (process.env.METAFS_BIN) candidates.push(process.env.METAFS_BIN);
  for (const dir of (process.env.PATH || "").split(path.delimiter).filter(Boolean)) {
    candidates.push(path.join(dir, "metafs"));
  }
  const home = os.homedir();
  if (home) candidates.push(path.join(home, ".local", "bin", "metafs"));
  if (process.env.PLUGIN_DATA) candidates.push(path.join(process.env.PLUGIN_DATA, "bin", "metafs"));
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
    if (st.isFile() && st.size <= 4096 && /metafs[- ]barrier/i.test(fs.readFileSync(dotGit, "utf8"))) {
      return true;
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
  if (!bin) return { ok: false, exitCode: 127, json: null, stdout: "", stderr: "metafs binary not found", bin: null };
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
  if (!bin) return { ok: false, exitCode: 127, json: null, stdout: "", stderr: "metafs binary not found", bin: null };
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
  const pins = Array.isArray(refs.refs)
    ? refs.refs.filter((r) => r && typeof r === "object" && r.kind === "pin")
    : Array.isArray(refs.pins)
      ? refs.pins
      : [];
  return { refs, pins };
}

export function isMetaFsRepoSync(startDir, opts = {}) {
  const gitRoot = findGitRoot(startDir);
  if (!gitRoot || !fs.existsSync(path.join(gitRoot, ".metafs", "state.db"))) {
    return { initialized: false, gitRoot, bin: null, lsRes: null };
  }
  const bin = resolveMetafsBin();
  if (!bin) return { initialized: false, gitRoot, bin: null, lsRes: null };
  if (opts.fast === true) return { initialized: true, gitRoot, bin, lsRes: null };
  const lsRes = runMetafsJsonSync(["ls"], gitRoot, 2500);
  return { initialized: Boolean(lsRes.ok && lsRes.json?.ok === true), gitRoot, bin, lsRes };
}

const GIT_GLOBAL_VALUE_FLAGS = wordSet("-C --git-dir --work-tree -c --namespace --exec-path --super-prefix --config-env");
const GIT_GLOBAL_BOOL_FLAGS = wordSet(
  "-p --paginate -P --no-pager --no-replace-objects --bare --no-optional-locks --literal-pathspecs --glob-pathspecs --noglob-pathspecs --icase-pathspecs"
);

function inspectGitInvocation(tokens, gitIdx) {
  let j = gitIdx + 1;
  const repoHints = [];
  while (j < tokens.length) {
    const t = tokens[j];
    if (t === "--") return { subIdx: -1, repoHints };
    if (GIT_GLOBAL_BOOL_FLAGS.has(t)) {
      j += 1;
      continue;
    }
    const eq = t.indexOf("=");
    const flag = eq >= 0 ? t.slice(0, eq) : t;
    if (GIT_GLOBAL_VALUE_FLAGS.has(flag)) {
      const val = eq >= 0 ? t.slice(eq + 1) : tokens[j + 1];
      if ((flag === "-C" || flag === "--git-dir" || flag === "--work-tree") && typeof val === "string" && val) {
        repoHints.push(flag === "--git-dir" && path.basename(val) === ".git" ? path.dirname(val) : val);
      }
      j += eq >= 0 ? 1 : 2;
      continue;
    }
    if ((t.startsWith("-C") || t.startsWith("-c")) && t.length > 2) {
      if (t.startsWith("-C")) repoHints.push(t.slice(2));
      j += 1;
      continue;
    }
    if (t.startsWith("-")) {
      j += 1;
      continue;
    }
    return { subIdx: j, repoHints };
  }
  return { subIdx: -1, repoHints };
}

function findGitSubcommandIndex(tokens, gitIdx) {
  return inspectGitInvocation(tokens, gitIdx).subIdx;
}

function unwrapMetafsExecSlice(tokens, words = null) {
  let curTokens = tokens;
  let curWords = words;
  let enteredExec = false;
  for (let hop = 0; hop < 6; hop += 1) {
    const cmdIdx = peelCommandWrappers(curTokens);
    if (cmdIdx >= curTokens.length || path.basename(curTokens[cmdIdx]) !== "metafs") {
      return { tokens: curTokens, words: curWords, cmdIdx, enteredExec };
    }
    let subIdx = cmdIdx + 1;
    while (subIdx < curTokens.length && (curTokens[subIdx] === "--json" || curTokens[subIdx] === "--dry-run")) {
      subIdx += 1;
    }
    const sub = curTokens[subIdx] || "";
    const isExecLike = sub === "exec" || sub === "try" || (sub === "sys" && curTokens[subIdx + 1] === "warm");
    if (!isExecLike) {
      return { tokens: curTokens, words: curWords, cmdIdx, enteredExec };
    }
    const sepIdx = curTokens.indexOf("--", subIdx + 1);
    if (sepIdx < 0 || sepIdx + 1 >= curTokens.length) {
      return { tokens: curTokens, words: curWords, cmdIdx, enteredExec };
    }
    curTokens = curTokens.slice(sepIdx + 1);
    curWords = curWords ? curWords.slice(sepIdx + 1) : null;
    enteredExec = true;
  }
  return { tokens: curTokens, words: curWords, cmdIdx: peelCommandWrappers(curTokens), enteredExec };
}

function extractShellHeredocScripts(seg, tokens, cmdIdx) {
  const u = unwrapMetafsExecSlice(tokens);
  const effTokens = u.enteredExec ? u.tokens : tokens;
  const effIdx = u.enteredExec ? u.cmdIdx : cmdIdx;
  if (effIdx >= effTokens.length || !SHELL_BIN_NAMES.has(path.basename(effTokens[effIdx]))) return [];
  if (getShellCommandArg(effTokens, effIdx) !== null) return [];
  return seg.redirs.filter((r) => typeof r.heredocBody === "string" && r.heredocBody.length > 0).map((r) => r.heredocBody);
}

function matchGitWorktreeAddInTokens(tokens, depth = 0, targetDirs = null, simCwd = "") {
  if (!tokens || tokens.length === 0) return null;
  if (depth > 6) return tokens.includes("worktree") && tokens.includes("add") ? tokens.join(" ") : null;
  const { tokens: effTokens, cmdIdx: idx } = unwrapMetafsExecSlice(tokens);
  if (idx >= effTokens.length) return null;
  const shellScript = getShellCommandArg(effTokens, idx);
  if (shellScript !== null) return findGitWorktreeAddMatch(shellScript, depth + 1, targetDirs, simCwd);
  if (path.basename(effTokens[idx]) !== "git") return null;
  const { subIdx, repoHints } = inspectGitInvocation(effTokens, idx);
  if (subIdx < 0 || effTokens[subIdx] !== "worktree") return null;
  for (let k = subIdx + 1; k < effTokens.length; k += 1) {
    if (effTokens[k].startsWith("-")) continue;
    if (effTokens[k] === "add") {
      if (targetDirs) {
        if (simCwd) targetDirs.push(simCwd);
        for (const hint of repoHints) targetDirs.push(simCwd && !path.isAbsolute(hint) ? path.resolve(simCwd, hint) : hint);
      }
      return effTokens.slice(idx).join(" ");
    }
    return null;
  }
  return null;
}

function findGitWorktreeAddMatch(rawCmd, depth = 0, targetDirs = null, baseCwd = "", preLex = null) {
  if (typeof rawCmd !== "string" || !rawCmd) return null;
  if (depth > 6) return /\bgit\b/.test(rawCmd) && /\bworktree\b[\s\S]*\badd\b/.test(rawCmd) ? rawCmd : null;
  const lex = preLex || lexShellCommand(rawCmd);
  if (!lex.ok) return /\bgit\b[^\n]*\bworktree\s+add\b/.test(rawCmd) ? rawCmd : null;
  let simCwd = baseCwd;
  for (const seg of lex.segments) {
    for (const sub of seg.substitutions) {
      const m = findGitWorktreeAddMatch(sub, depth + 1, targetDirs, simCwd);
      if (m) return m;
    }
    const tokens = seg.tokens;
    const cmdIdx = peelCommandWrappers(tokens);
    for (const hdScript of extractShellHeredocScripts(seg, tokens, cmdIdx)) {
      const m = findGitWorktreeAddMatch(hdScript, depth + 1, targetDirs, simCwd);
      if (m) return m;
    }
    const m = matchGitWorktreeAddInTokens(tokens, depth, targetDirs, simCwd);
    if (m) return m;
    if (cmdIdx < tokens.length && (tokens[cmdIdx] === "cd" || tokens[cmdIdx] === "pushd")) {
      const cdWord = extractCdTargetWord(seg, cmdIdx);
      if (cdWord && !cdWord.hasExpansion && cdWord.value !== "-" && seg.opAfter !== "|" && seg.opAfter !== "|&") {
        simCwd = simCwd ? path.resolve(simCwd, cdWord.value) : cdWord.value;
      }
    }
  }
  return null;
}

function isInsideMetafsWorkPath(candPath, hostRoots = []) {
  const norm = path.resolve(candPath);
  const realRes = resolveRealPathFollowingDangling(norm);
  const real = realRes.ok ? realRes.real : norm;
  for (const p of [norm, real]) {
    for (const hr of hostRoots) {
      if (!hr) continue;
      const metaNodes = path.join(hr, ".metafs", "nodes");
      if (isInside(p, metaNodes)) {
        const relParts = path.relative(metaNodes, p).split(path.sep).filter(Boolean);
        if (relParts.length >= 2 && relParts[1] === "work") return true;
      }
    }
    for (let walk = p; ; ) {
      if (path.basename(walk) === "work") {
        const nodeDir = path.dirname(walk);
        const nodesDir = path.dirname(nodeDir);
        const metafsDir = path.dirname(nodesDir);
        const nodeId = path.basename(nodeDir);
        if (
          nodeId &&
          nodeId !== "." &&
          nodeId !== ".." &&
          path.basename(nodesDir) === "nodes" &&
          path.basename(metafsDir) === ".metafs" &&
          (hostRoots.some((hr) => hr && path.resolve(hr) === path.dirname(metafsDir)) ||
            pathExistsSafe(path.join(metafsDir, "state.db")))
        ) {
          return true;
        }
      }
      const parent = path.dirname(walk);
      if (parent === walk) break;
      walk = parent;
    }
  }
  return false;
}

const GIT_INIT_VALUE_FLAGS = wordSet("-b --initial-branch --template --separate-git-dir --object-format --ref-format -c");

function getEffectiveTmpDir() {
  return path.resolve(process.env.TMPDIR || os.tmpdir() || "/tmp");
}

function getEffectiveHomeDir(roots = null) {
  const raw = roots?.homeDir || process.env.HOME || os.homedir();
  return raw ? path.resolve(raw) : "";
}

function isSafeExternalTmpPrefix(rawArg) {
  if (typeof rawArg !== "string" || !rawArg || /(?:^|\/)\.\.(?:\/|$)/.test(rawArg)) return false;
  return (
    rawArg === "/tmp" ||
    rawArg.startsWith("/tmp/") ||
    rawArg === "/private/tmp" ||
    rawArg.startsWith("/private/tmp/") ||
    rawArg.startsWith("/var/folders/") ||
    rawArg.startsWith("/private/var/folders/") ||
    rawArg === "$TMPDIR" ||
    rawArg.startsWith("$TMPDIR/") ||
    rawArg === "${TMPDIR}" ||
    rawArg.startsWith("${TMPDIR")
  );
}

function isSafeMktempCommand(innerCmd) {
  if (typeof innerCmd !== "string" || !innerCmd.includes("mktemp")) return false;
  const subLex = lexShellCommand(innerCmd.trim());
  if (!subLex.ok || subLex.segments.length !== 1 || subLex.substitutions.length > 0) return false;
  const seg = subLex.segments[0];
  if (seg.redirs.length > 0) return false;
  const toks = seg.tokens;
  const cmdIdx = peelCommandWrappers(toks);
  if (cmdIdx >= toks.length || hasUnsafeWrapperOption(toks, cmdIdx) || path.basename(toks[cmdIdx]) !== "mktemp") return false;
  let hasTFlag = false;
  for (let i = cmdIdx + 1; i < toks.length; i += 1) {
    const t = toks[i];
    if (t === "--") continue;
    if (t === "-d" || t === "-u" || t === "-q" || /^-[duq]+$/.test(t)) continue;
    if (t === "-t") {
      hasTFlag = true;
      i += 1;
      continue;
    }
    if (t.startsWith("-t") && t.length > 2) {
      hasTFlag = true;
      continue;
    }
    if (t === "--suffix") {
      i += 1;
      continue;
    }
    if (t.startsWith("--suffix=")) continue;
    if (t === "-p" || t === "--tmpdir") {
      const dirArg = toks[++i] || "";
      if (!dirArg || !isSafeExternalTmpPrefix(dirArg)) return false;
      continue;
    }
    if (t.startsWith("--tmpdir=")) {
      const dirArg = t.slice("--tmpdir=".length);
      if (dirArg && !isSafeExternalTmpPrefix(dirArg)) return false;
      continue;
    }
    if (t.startsWith("-")) return false;
    if (!hasTFlag && !isSafeExternalTmpPrefix(t)) return false;
  }
  return true;
}

function replaceCmdSubstSpans(str, nonMktempPlaceholder = null) {
  if (typeof str !== "string" || (!str.includes("$(") && !str.includes("`"))) return str;
  let out = "";
  for (let i = 0; i < str.length; i += 1) {
    const ch = str[i];
    if (ch === "$" && str[i + 1] === "(") {
      const sub = scanBalancedDelimiter(str, i + 1, "(", ")");
      if (sub.ok) {
        if (isSafeMktempCommand(sub.inner)) out += "/tmp/__mktemp__";
        else if (nonMktempPlaceholder !== null) out += nonMktempPlaceholder;
        else out += sub.raw;
        i = sub.endIdx;
        continue;
      }
    } else if (ch === "`") {
      const bt = scanBacktickSubst(str, i);
      if (bt.ok) {
        if (isSafeMktempCommand(bt.inner)) out += "/tmp/__mktemp__";
        else if (nonMktempPlaceholder !== null) out += nonMktempPlaceholder;
        else out += bt.raw;
        i = bt.endIdx;
        continue;
      }
    }
    out += ch;
  }
  return out;
}

function lookupTrackedOrEnvPathVar(name, varMap, roots = null, curCwd = "") {
  if (name === "METAFS_HOME") return undefined;
  if (varMap && varMap.has(name)) return varMap.get(name);
  if (name === "TMPDIR") return getEffectiveTmpDir();
  if (name === "HOME") {
    const h = getEffectiveHomeDir(roots);
    return h || undefined;
  }
  if (name === "PWD" && curCwd) return path.resolve(curCwd);
  return undefined;
}

function expandKnownPathVarsAndTilde(rawStr, { varMap = null, roots = null, curCwd = "", hasCmdSubst = false, rawSlice = "" } = {}) {
  if (typeof rawStr !== "string" || !rawStr) return rawStr;
  let cur = hasCmdSubst ? replaceCmdSubstSpans(rawStr, null) : rawStr;
  if (cur.includes("${")) {
    cur = cur.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)(?:(?::-|-|:=|=|%%?)([^}]*))?\}/g, (orig, name, arg, offset, full) => {
      const mapped = lookupTrackedOrEnvPathVar(name, varMap, roots, curCwd);
      const isTrim = full.slice(offset + 2 + name.length).startsWith("%");
      if (mapped !== undefined) return isTrim && arg === "/" ? mapped.replace(/\/+$/, "") : mapped;
      if (!isTrim && name !== "METAFS_HOME" && arg !== undefined && arg.length > 0) return arg;
      return orig;
    });
  }
  if (/\$[A-Za-z_]/.test(cur)) {
    cur = cur.replace(/\$([A-Za-z_][A-Za-z0-9_]*)/g, (orig, n) => {
      const mapped = lookupTrackedOrEnvPathVar(n, varMap, roots, curCwd);
      return mapped !== undefined ? mapped : orig;
    });
  }
  const homeDir = getEffectiveHomeDir(roots);
  const rawAllowsLeadingTilde = !rawSlice || (rawSlice[0] !== "'" && rawSlice[0] !== '"' && rawSlice[0] !== "\\");
  if (homeDir && rawAllowsLeadingTilde && (cur === "~" || cur.startsWith("~/"))) {
    cur = cur === "~" ? homeDir : path.join(homeDir, cur.slice(2));
  }
  return cur;
}

function extractGitInitTargets(tokens, words, cmdIdx, subIdx, repoHints, simCwd, varMap = null) {
  let initDir = simCwd;
  const extraGitDirs = [];
  let unknownExpansion = false;
  const applyDir = (rawArg, wordObj, base) => {
    const exp = expandKnownPathVarsAndTilde(rawArg, {
      varMap,
      curCwd: base,
      hasCmdSubst: Boolean(wordObj?.hasCmdSubst) || rawArg.includes("$(") || rawArg.includes("`"),
      rawSlice: wordObj?.raw || "",
    });
    if (/[$`]/.test(exp)) unknownExpansion = true;
    return base ? path.resolve(base, exp) : path.resolve(exp);
  };
  for (const hint of repoHints) initDir = applyDir(hint, null, initDir);
  for (let k = subIdx + 1; k < tokens.length; k += 1) {
    const arg = tokens[k];
    const w = words ? words[k] : null;
    if (arg === "--") {
      if (k + 1 < tokens.length) initDir = applyDir(tokens[k + 1], words ? words[k + 1] : null, initDir);
      break;
    }
    if (arg === "--separate-git-dir") {
      if (k + 1 < tokens.length) extraGitDirs.push(applyDir(tokens[k + 1], words ? words[k + 1] : null, simCwd));
      k += 1;
      continue;
    }
    if (arg.startsWith("--separate-git-dir=")) {
      const val = arg.slice("--separate-git-dir=".length);
      const rawEq = w?.raw ? w.raw.indexOf("=") : -1;
      const valRaw = rawEq >= 0 ? w.raw.slice(rawEq + 1) : "";
      extraGitDirs.push(applyDir(val, { hasCmdSubst: w?.hasCmdSubst, raw: valRaw }, simCwd));
      continue;
    }
    if (GIT_INIT_VALUE_FLAGS.has(arg)) {
      k += 1;
      continue;
    }
    if (arg.startsWith("-")) continue;
    initDir = applyDir(arg, w, initDir);
    break;
  }
  return { initDir, extraGitDirs, unknownExpansion };
}

export function findGitInitMatch(
  rawCmd,
  { hostOnlyWorkTargets = false, baseDir = "", workDir = "", hostRoots = [], forbiddenRoots = null, preLex = null } = {},
  depth = 0
) {
  if (typeof rawCmd !== "string" || !rawCmd) return null;
  if (depth > 6) return /\bgit\b/.test(rawCmd) && /\binit\b/.test(rawCmd) ? rawCmd : null;
  const lex = preLex || lexShellCommand(rawCmd);
  if (!lex.ok) {
    const hit = hostOnlyWorkTargets
      ? /\.metafs\/nodes\/[^/\s"']+\/work\b[^\n]*\binit\b/.test(rawCmd)
      : /\bgit\b[^\n]*\binit\b/.test(rawCmd);
    return hit ? rawCmd : null;
  }
  const hasScopedForbidden = Array.isArray(forbiddenRoots) && forbiddenRoots.length > 0;
  const normForbidden = hasScopedForbidden
    ? [...new Set(forbiddenRoots.filter(Boolean).flatMap((r) => [path.resolve(r), safeRealOrResolved(r)]))]
    : [];
  let simCwd = baseDir ? path.resolve(baseDir) : "";
  const cwdStack = [];
  let varMap = new Map();
  for (const seg of lex.segments) {
    for (let k = 0; k < seg.subshellOpens; k += 1) cwdStack.push({ cwd: simCwd, varMap: new Map(varMap) });
    recordSegmentAssignments(seg, varMap);
    for (const sub of seg.substitutions) {
      const m = findGitInitMatch(sub, { hostOnlyWorkTargets, baseDir: simCwd, workDir, hostRoots, forbiddenRoots }, depth + 1);
      if (m) return m;
    }
    const tokens = seg.tokens;
    const unwrapped = unwrapMetafsExecSlice(tokens, seg.words);
    const effTokens = unwrapped.tokens;
    const effWords = unwrapped.words;
    const cmdIdx = unwrapped.cmdIdx;
    let activeSimCwd = simCwd;
    if (unwrapped.enteredExec) {
      if (workDir) {
        activeSimCwd = path.resolve(workDir);
      } else if (hostRoots.length > 0 && hostRoots[0]) {
        activeSimCwd = path.join(path.resolve(hostRoots[0]), ".metafs", "nodes", "__exec__", "work");
      } else {
        const inferredHost = simCwd ? findInitializedMetafsHostForPath(simCwd) : null;
        if (inferredHost) activeSimCwd = path.join(inferredHost, ".metafs", "nodes", "__exec__", "work");
      }
    }
    const shellScript = cmdIdx < effTokens.length ? getShellCommandArg(effTokens, cmdIdx) : null;
    if (shellScript !== null) {
      const m = findGitInitMatch(shellScript, { hostOnlyWorkTargets, baseDir: activeSimCwd, workDir, hostRoots, forbiddenRoots }, depth + 1);
      if (m) return m;
    }
    for (const hdScript of extractShellHeredocScripts(seg, effTokens, cmdIdx)) {
      const m = findGitInitMatch(hdScript, { hostOnlyWorkTargets, baseDir: activeSimCwd, workDir, hostRoots, forbiddenRoots }, depth + 1);
      if (m) return m;
    }
    if (cmdIdx < effTokens.length && path.basename(effTokens[cmdIdx]) === "git") {
      const { subIdx, repoHints } = inspectGitInvocation(effTokens, cmdIdx);
      if (subIdx >= 0 && effTokens[subIdx] === "init") {
        if (!hostOnlyWorkTargets && !hasScopedForbidden) return effTokens.slice(cmdIdx).join(" ");
        const { initDir, extraGitDirs, unknownExpansion } = extractGitInitTargets(
          effTokens,
          effWords,
          cmdIdx,
          subIdx,
          repoHints,
          activeSimCwd,
          varMap
        );
        const targetDirs = [initDir, ...extraGitDirs].filter(Boolean);
        if (hostOnlyWorkTargets) {
          if (targetDirs.some((d) => isInsideMetafsWorkPath(d, hostRoots))) return effTokens.slice(cmdIdx).join(" ");
        } else if (hasScopedForbidden) {
          if (unknownExpansion || targetDirs.length === 0) return effTokens.slice(cmdIdx).join(" ");
          const hitsForbidden = targetDirs.some((d) => {
            const dLex = path.resolve(d);
            const dReal = safeRealOrResolved(dLex);
            if (isInsideMetafsWorkPath(dLex, normForbidden)) return true;
            return normForbidden.some((fr) => isInside(dLex, fr) || isInside(dReal, fr) || isInside(fr, dReal));
          });
          if (hitsForbidden) return effTokens.slice(cmdIdx).join(" ");
        }
      }
    }
    if (!unwrapped.enteredExec && cmdIdx < effTokens.length && (effTokens[cmdIdx] === "cd" || effTokens[cmdIdx] === "pushd")) {
      const cdWord = extractCdTargetWord(seg, cmdIdx);
      if (cdWord && cdWord.value !== "-" && seg.opAfter !== "|" && seg.opAfter !== "|&") {
        const expCd = expandKnownPathVarsAndTilde(cdWord.value, {
          varMap,
          curCwd: simCwd,
          hasCmdSubst: cdWord.hasCmdSubst,
          rawSlice: cdWord.raw,
        });
        if (!/[$`*?[\]]/.test(expCd)) {
          simCwd = simCwd ? path.resolve(simCwd, expCd) : path.resolve(expCd);
        }
      }
    }
    for (let k = 0; k < seg.subshellCloses; k += 1) {
      if (cwdStack.length > 0) {
        const snap = cwdStack.pop();
        simCwd = snap.cwd;
        varMap = snap.varMap;
      }
    }
  }
  return null;
}

export function commandHasGitInit(rawCmd, opts = {}) {
  return Boolean(findGitInitMatch(rawCmd, opts));
}

function formatWorktreeDenyReason(snippet) {
  return `This repository is managed by MetaFS: blocked \`git worktree add\` (${fmtSnippet(snippet)}). Create an isolated CoW workspace with \`metafs_prepare_worker\` or \`metafs create <name> --from host --json\` instead.`;
}

function formatGitInitDenyReason(snippet, wsHint = "<ws>") {
  return `MetaFS guardrail: blocked \`git init\` (${fmtSnippet(snippet)}) — MetaFS workspace \`work/\` intentionally has no \`.git\` directory; run read-only git queries via \`metafs exec ${wsHint} --no-slot --git-shim=readonly -- git status\` and checkpoint with \`metafs snap ${wsHint} -m "<msg>" --json\`.`;
}

function findInitializedMetafsHostForPath(targetPath) {
  const norm = path.resolve(targetPath);
  const realRes = resolveRealPathFollowingDangling(norm);
  const real = realRes.ok ? realRes.real : norm;
  for (const start of [norm, real]) {
    for (let cur = start; ; ) {
      if (path.basename(cur) === ".metafs") {
        if (pathExistsSafe(path.join(cur, "state.db"))) return path.dirname(cur);
      } else if (pathExistsSafe(path.join(cur, ".metafs", "state.db"))) {
        return cur;
      }
      const parent = path.dirname(cur);
      if (parent === cur) break;
      cur = parent;
    }
  }
  return null;
}

function isOuterHostClobberTarget(rawTarget, curCwd, opts = {}) {
  if (typeof rawTarget !== "string" || !rawTarget || rawTarget === "/dev/null" || rawTarget === "-") return null;
  const base = curCwd ? path.resolve(curCwd) : process.cwd();
  const expanded = expandKnownPathVarsAndTilde(rawTarget, {
    varMap: opts.varMap || null,
    curCwd: base,
    hasCmdSubst: Boolean(opts.hasCmdSubst),
    rawSlice: opts.rawSlice || "",
  });
  if (!expanded || expanded === "/dev/null" || expanded === "-" || expanded === "/dev" || expanded.startsWith("/dev/")) {
    return null;
  }
  const homeDir = getEffectiveHomeDir();
  const metafsHome = path.resolve(process.env.METAFS_HOME || (homeDir ? path.join(homeDir, ".metafs") : ".metafs"));
  if (/^\$\{?METAFS_HOME\b/.test(expanded)) {
    return { hostRoot: metafsHome, resolvedTarget: expanded };
  }
  const absLex = path.resolve(base, expanded);
  const realRes = resolveRealPathFollowingDangling(absLex);
  const absReal = realRes.ok ? realRes.real : absLex;
  const metafsHomeReal = safeRealOrResolved(metafsHome);
  if (isInside(absLex, metafsHome) || isInside(absReal, metafsHomeReal)) {
    return { hostRoot: metafsHome, resolvedTarget: absLex };
  }
  if (homeDir) {
    const defaultHomeMetafs = path.join(homeDir, ".metafs");
    const defaultHomeMetafsReal = safeRealOrResolved(defaultHomeMetafs);
    if (isInside(absLex, defaultHomeMetafs) || isInside(absReal, defaultHomeMetafsReal)) {
      return { hostRoot: defaultHomeMetafs, resolvedTarget: absLex };
    }
    const pluginsDir = path.join(homeDir, ".gemini", "config", "plugins");
    const pluginsReal = safeRealOrResolved(pluginsDir);
    if (isInside(absLex, pluginsDir) || isInside(absReal, pluginsReal)) {
      return { hostRoot: pluginsDir, resolvedTarget: absLex };
    }
  }
  const hostRoot = findInitializedMetafsHostForPath(absLex) || findInitializedMetafsHostForPath(absReal) || findInitializedMetafsHostForPath(base);
  if (!hostRoot) return null;
  const hostReal = safeRealOrResolved(hostRoot);
  if (!isInside(absLex, hostRoot) && !isInside(absReal, hostReal)) return null;
  if (isInsideMetafsWorkPath(absLex, [hostRoot, hostReal]) && isInsideMetafsWorkPath(absReal, [hostRoot, hostReal])) return null;
  return { hostRoot, resolvedTarget: absLex };
}

export function findOuterMetafsExecHostWriteReason(rawCmd, baseCwd = "", preLex = null, depth = 0) {
  if (typeof rawCmd !== "string" || !rawCmd || depth > 4) return null;
  return withRealPathCache(() => {
    const lex = preLex || lexShellCommand(rawCmd);
    if (!lex.ok) return null;
    let simCwd = baseCwd ? path.resolve(baseCwd) : process.cwd();
    const cwdStack = [];
    let varMap = new Map();
    let activeExec = null;

    for (const seg of lex.segments) {
      for (const g of seg.groupOpens) cwdStack.push({ kind: g, cwd: simCwd, varMap: new Map(varMap) });
      if (seg.opBefore !== "|" && seg.opBefore !== "|&" && !(seg.words.length === 0 && seg.groupCloses.length > 0)) activeExec = null;
      recordSegmentAssignments(seg, varMap);

      const tokens = seg.tokens;
      const cmdIdx = peelCommandWrappers(tokens);
      const shellScript = cmdIdx < tokens.length ? getShellCommandArg(tokens, cmdIdx) : null;
      if (shellScript !== null && cmdIdx < tokens.length && path.basename(tokens[cmdIdx]) !== "metafs") {
        const subReason = findOuterMetafsExecHostWriteReason(shellScript, simCwd, null, depth + 1);
        if (subReason) return subReason;
      }

      if (cmdIdx < tokens.length && path.basename(tokens[cmdIdx]) === "metafs") {
        let subIdx = cmdIdx + 1;
        while (subIdx < tokens.length && (tokens[subIdx] === "--json" || tokens[subIdx] === "--dry-run")) subIdx += 1;
        const sub = tokens[subIdx] || "";
        const isSysWarm = sub === "sys" && tokens[subIdx + 1] === "warm";
        if (sub === "exec" || sub === "try" || isSysWarm) {
          let wsName = "<ws>";
          if (!isSysWarm) {
            const parsed = parseWsSubcmdArgs("exec", tokens.slice(subIdx + 1), "<ws>");
            if (parsed.targetWs) wsName = parsed.targetWs;
          }
          activeExec = { subLabel: isSysWarm ? "sys warm" : sub, wsName };
        }
      }

      if (activeExec) {
        for (const r of seg.redirs) {
          if (r.isFdDup || !r.target || !r.op.includes(">")) continue;
          const tv = r.target.value;
          const redirSnap = r.afterCloses > 0 && cwdStack.length >= r.afterCloses ? cwdStack[cwdStack.length - r.afterCloses] : null;
          const redirCwd = redirSnap ? redirSnap.cwd : simCwd;
          const redirVars = redirSnap ? redirSnap.varMap : varMap;
          const hit = isOuterHostClobberTarget(tv, redirCwd, {
            varMap: redirVars,
            hasCmdSubst: r.target.hasCmdSubst,
            rawSlice: r.target.raw,
          });
          if (hit) {
            const fixCmd =
              activeExec.subLabel === "sys warm"
                ? `metafs sys warm -- sh -c '<cmd> ${r.op} ${r.target.raw || tv}'`
                : `metafs ${activeExec.subLabel} ${activeExec.wsName} --git-shim=readonly -- sh -c '<cmd> ${r.op} ${r.target.raw || tv}'`;
            return `MetaFS guardrail: outer-shell redirection \`${r.op} ${fmtSnippet(r.target.raw || tv)}\` on \`metafs ${activeExec.subLabel}\` executes in host directory \`${redirCwd}\` and would clobber \`${hit.resolvedTarget}\` before entering \`work/\` — move the redirection inside \`sh -c\`: \`${fixCmd}\`.`;
          }
        }
        if ((seg.opBefore === "|" || seg.opBefore === "|&") && cmdIdx < tokens.length) {
          const pipeBase = path.basename(tokens[cmdIdx]);
          if (pipeBase === "tee") {
            for (let k = cmdIdx + 1; k < tokens.length; k += 1) {
              const arg = tokens[k];
              if (arg === "--") continue;
              if (arg.startsWith("-") && arg.length > 1) continue;
              const w = seg.words[k];
              const hit = isOuterHostClobberTarget(arg, simCwd, {
                varMap,
                hasCmdSubst: Boolean(w?.hasCmdSubst),
                rawSlice: w?.raw || "",
              });
              if (hit) {
                return `MetaFS guardrail: piped \`tee ${fmtSnippet(arg)}\` after \`metafs ${activeExec.subLabel}\` runs in host directory \`${simCwd}\` and would clobber \`${hit.resolvedTarget}\` — wrap the pipeline inside \`sh -c\`: \`metafs ${activeExec.subLabel === "sys warm" ? "sys warm" : `${activeExec.subLabel} ${activeExec.wsName} --git-shim=readonly`} -- sh -c '<cmd> | tee ${w?.raw || arg}'\`.`;
              }
            }
          } else if (pipeBase === "sort") {
            for (let k = cmdIdx + 1; k < tokens.length; k += 1) {
              const a = tokens[k];
              let outArg = null;
              let outWord = null;
              let outRawSlice = "";
              if ((a === "-o" || a === "--output") && k + 1 < tokens.length) {
                outArg = tokens[++k];
                outWord = seg.words[k];
                outRawSlice = outWord?.raw || "";
              } else if (a.startsWith("--output=")) {
                outArg = a.slice("--output=".length);
                outWord = seg.words[k];
                const eqPos = outWord?.raw ? outWord.raw.indexOf("=") : -1;
                outRawSlice = eqPos >= 0 ? outWord.raw.slice(eqPos + 1) : "";
              } else if (/^-[bcdfghiMnrsuzV]*o.+/.test(a)) {
                outArg = a.slice(a.indexOf("o") + 1);
                outWord = seg.words[k];
                const oPos = outWord?.raw ? outWord.raw.indexOf("o") : -1;
                outRawSlice = oPos >= 0 ? outWord.raw.slice(oPos + 1) : "";
              } else if (/^-[bcdfghiMnrsuzV]*o$/.test(a) && k + 1 < tokens.length) {
                outArg = tokens[++k];
                outWord = seg.words[k];
                outRawSlice = outWord?.raw || "";
              }
              if (outArg) {
                const hit = isOuterHostClobberTarget(outArg, simCwd, {
                  varMap,
                  hasCmdSubst: Boolean(outWord?.hasCmdSubst),
                  rawSlice: outRawSlice,
                });
                if (hit) {
                  return `MetaFS guardrail: piped \`sort -o ${fmtSnippet(outArg)}\` after \`metafs ${activeExec.subLabel}\` runs in host directory \`${simCwd}\` and would clobber \`${hit.resolvedTarget}\` — move the pipeline inside \`metafs ${activeExec.subLabel} ${activeExec.wsName} -- sh -c '...'\`.`;
                }
              }
            }
          }
        }
      }

      if (cmdIdx < tokens.length && (tokens[cmdIdx] === "cd" || tokens[cmdIdx] === "pushd")) {
        const cdWord = extractCdTargetWord(seg, cmdIdx);
        if (cdWord && cdWord.value !== "-" && seg.opAfter !== "|" && seg.opAfter !== "|&") {
          const expCd = expandKnownPathVarsAndTilde(cdWord.value, {
            varMap,
            curCwd: simCwd,
            hasCmdSubst: cdWord.hasCmdSubst,
            rawSlice: cdWord.raw,
          });
          if (!/[$`*?[\]]/.test(expCd)) {
            simCwd = path.resolve(simCwd, expCd);
          }
        }
      }
      for (const g of seg.groupCloses) {
        if (cwdStack.length > 0) {
          const snap = cwdStack.pop();
          if (g === "(") {
            simCwd = snap.cwd;
            varMap = snap.varMap;
          }
        }
      }
    }
    return null;
  });
}

export function detectWorktreeIntercept(toolName, args, baseCwd = "", preLex = null) {
  const name = String(toolName || "");
  const a = args && typeof args === "object" ? args : {};

  if (SHELL_TOOLS.has(name)) {
    const rawCmd = String(a.CommandLine ?? a.command ?? a.cmd ?? "");
    if (!rawCmd) return null;
    const targetDirs = [];
    const match = findGitWorktreeAddMatch(rawCmd, 0, targetDirs, baseCwd, preLex);
    if (match) {
      return { kind: "git_worktree_add", reason: formatWorktreeDenyReason(match), targetDirs };
    }
    return null;
  }

  if (/swarm/i.test(name)) {
    const action = String(a.action || "").toLowerCase();
    const ws = String(a.workspace || "").toLowerCase();
    if (action === "add" && (ws === "share" || ws === "branch")) {
      return {
        kind: "swarm_worktree",
        reason: `This repository is managed by MetaFS: blocked \`${name}\` with \`workspace: "${ws}"\` (creates a cold git worktree/clone). Call \`metafs_prepare_worker\` (or \`metafs create <name> --from host --json\`) first, then spawn the worker with \`workspace: "inherit"\` using \`worker_brief\`.`,
      };
    }
    return null;
  }

  if (/subagent/i.test(name)) {
    const ws = String(a.Workspace ?? a.workspace ?? "").toLowerCase();
    if (ws === "share" || ws === "branch") {
      return {
        kind: "subagent_worktree",
        reason: `This repository is managed by MetaFS: blocked \`${name}\` with \`Workspace: "${ws}"\` (creates a cold git worktree/clone). Provision a MetaFS workspace via \`metafs_prepare_worker\` / \`metafs create\` and invoke the subagent with \`Workspace: "inherit"\` targeting \`work_path\`.`,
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
    const portRange = typeof portBase === "number" && typeof stride === "number" ? `${portBase}..${portBase + stride - 1}` : "n/a";
    bindingLines.push(`- Slot/Namespace: slot=${bindings.slot ?? "null"}, namespace=${bindings.namespace ?? "n/a"}, port_range=${portRange}`);
    if (bindings.bindings_file) bindingLines.push(`- Bindings JSON (0444, read-only): \`${bindings.bindings_file}\``);
    const portEntries = bindings.ports && typeof bindings.ports === "object" ? Object.entries(bindings.ports) : [];
    if (portEntries.length > 0) bindingLines.push(`- Allocated ports: ${portEntries.map(([k, v]) => `${k}=${v?.value ?? v}`).join(", ")}`);
    const slotEntries = bindings.slots && typeof bindings.slots === "object" ? Object.entries(bindings.slots) : [];
    if (slotEntries.length > 0) bindingLines.push(`- Workspace slots (METAFS_SLOT_*): ${slotEntries.map(([k, v]) => `${k}=${v}`).join(", ")}`);
  } else {
    bindingLines.push("- Bindings: none (legacy slot=null)");
  }
  if (Array.isArray(warmCache) && warmCache.length > 0) {
    bindingLines.push(`- Warm cache: ${warmCache.map((w) => `${w.path}=${w.status}(${w.reason})`).join(", ")}`);
  }

  const handoffLine =
    briefMode === "swarm"
      ? `3. Post \`@coordinator [done] ws=${name} snap=<seq/sha> <concise summary + verification results>\` to the board.`
      : `3. Reply directly to the caller with: \`[done] ws=${name} snap=<seq/sha> <concise summary + verification results>\`.`;

  return [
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
  ].join("\n");
}

const JAIL_SYSTEM_MSG_RE = /\[Message\][^\n]*sender=[^\n]*content=\[metafs-jail v1\s+([^\]]+)\]/;
const JAIL_MARKER_RE = /\[metafs-jail v1\s+([^\]]+)\]/;
const SAFE_WS_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const SAFE_NODE_ID_RE = /^[A-Za-z0-9._-]*$/;
const READ_FILE_TOOLS = wordSet("read_file view_file view_file_outline view_code_item list_dir find_by_name grep_search");
const WRITE_FILE_TOOLS = wordSet("edit_file write_file write_to_file replace_file_content multi_replace_file_content delete_file NotebookEdit notebook_edit");
const FILE_PATH_KEYS = ["Path", "AbsolutePath", "TargetFile", "DirectoryPath", "SearchDirectory", "SearchPath", "File", "NotebookPath", "path", "file_path", "notebook_path"];
const FILE_PATH_ARRAY_KEYS = ["SearchPaths", "Paths", "paths"];
const SHELL_TOOLS = wordSet("run_command execute_command bash shell");
const SHELL_CMD_KEYS = ["CommandLine", "command", "cmd"];
const ALLOWED_METAFS_GLOBAL_SUBCMDS = wordSet("diff show ls refs leases ops");
const ALLOWED_METAFS_WS_SUBCMDS = wordSet("exec snap status env");
const ALLOWED_METAFS_INFO_FLAGS = wordSet("--version -V --help -h version help");
const FORBIDDEN_METAFS_SUBCMDS = wordSet("rm export restore sys create pin unpin fork try update");
const METAFS_EXEC_VALUE_FLAGS = wordSet("--git-shim --jobs --slot-wait-timeout --lock --lock-wait-timeout");
const METAFS_EXEC_BOOL_FLAGS = wordSet("--no-slot --json --dry-run");
const METAFS_ENV_VALUE_FLAGS = wordSet("--format --jobs --git-shim");
const METAFS_ENV_BOOL_FLAGS = wordSet("--json --dry-run");
const METAFS_SNAP_VALUE_FLAGS = wordSet("-m --message");
const METAFS_SNAP_BOOL_FLAGS = wordSet("--json --dry-run");
const METAFS_STATUS_BOOL_FLAGS = wordSet("--json --dry-run");
const SHELL_BIN_NAMES = wordSet("sh bash zsh");
const SHELL_CONTROL_KEYWORDS = wordSet("then else elif do if while until ! coproc");

const escapeRegExp = (str) => str.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const shellSingleQuote = (str) => `'${String(str).replace(/'/g, "'\\''")}'`;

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
  return r === d || r.startsWith(d.endsWith(path.sep) ? d : d + path.sep);
}

let activeRealPathCache = null;

function withRealPathCache(fn) {
  if (activeRealPathCache) return fn();
  activeRealPathCache = new Map();
  try {
    return fn();
  } finally {
    activeRealPathCache = null;
  }
}

export function resolveRealPathFollowingDangling(rawPath, maxHops = 40) {
  if (typeof rawPath !== "string" || rawPath.length === 0) {
    return { deny: "MetaFS jail: empty target path (fail-closed) — pass a concrete file path under your workspace `work_path`." };
  }
  if (rawPath.includes("\0")) {
    return { deny: "MetaFS jail: NUL byte in target path (fail-closed) — pass a valid UTF-8 path under your workspace `work_path`." };
  }
  const initialResolved = path.resolve(rawPath);
  if (activeRealPathCache && activeRealPathCache.has(initialResolved)) {
    return activeRealPathCache.get(initialResolved);
  }
  let remaining = initialResolved;
  let hops = 0;
  while (true) {
    const parsed = path.parse(remaining);
    let cur = parsed.root || path.sep;
    const parts = remaining.slice(parsed.root.length).split(path.sep).filter(Boolean);
    let restarted = false;
    for (let i = 0; i < parts.length; i += 1) {
      const next = path.join(cur, parts[i]);
      if (activeRealPathCache && i < parts.length - 1) {
        const cachedPrefix = activeRealPathCache.get(next);
        if (cachedPrefix && cachedPrefix.ok && cachedPrefix.real === next) {
          cur = next;
          continue;
        }
      }
      let st;
      try {
        st = fs.lstatSync(next);
      } catch (err) {
        const code = err?.code;
        if (code === "ENOENT" || code === "ENOTDIR") {
          const out = { ok: true, real: path.join(cur, ...parts.slice(i)) };
          if (activeRealPathCache) activeRealPathCache.set(initialResolved, out);
          return out;
        }
        if (code === "ELOOP") {
          return { deny: `MetaFS jail: symlink loop detected while resolving \`${fmtSnippet(rawPath)}\` (fail-closed) — use a direct path inside your workspace \`work_path\`.` };
        }
        return { deny: `MetaFS jail: unreadable path \`${fmtSnippet(rawPath)}\` (${code || "error"}, fail-closed) — target an accessible path inside your workspace \`work_path\`.` };
      }
      if (st.isSymbolicLink()) {
        hops += 1;
        if (hops > maxHops) {
          return { deny: `MetaFS jail: symlink loop detected while resolving \`${fmtSnippet(rawPath)}\` (fail-closed) — use a direct path inside your workspace \`work_path\`.` };
        }
        let target;
        try {
          target = fs.readlinkSync(next);
        } catch {
          return { deny: `MetaFS jail: unreadable symlink \`${fmtSnippet(next)}\` (fail-closed) — use a direct path inside your workspace \`work_path\`.` };
        }
        if (typeof target !== "string" || target.length === 0 || target.includes("\0")) {
          return { deny: `MetaFS jail: invalid symlink target at \`${fmtSnippet(next)}\` (fail-closed) — use a direct path inside your workspace \`work_path\`.` };
        }
        const rest = parts.slice(i + 1);
        remaining = path.isAbsolute(target) ? path.resolve(target, ...rest) : path.resolve(cur, target, ...rest);
        restarted = true;
        break;
      }
      if (activeRealPathCache) activeRealPathCache.set(next, { ok: true, real: next });
      cur = next;
    }
    if (!restarted) {
      const out = { ok: true, real: cur };
      if (activeRealPathCache) activeRealPathCache.set(initialResolved, out);
      return out;
    }
  }
}

function safeRealOrResolved(p) {
  const res = resolveRealPathFollowingDangling(p);
  return res.ok ? res.real : path.resolve(p);
}

export function findHostRepoRootFromWorkspace(startDir, bindingsFile = process.env.METAFS_BINDINGS_FILE || "") {
  if (typeof bindingsFile === "string" && bindingsFile.trim()) {
    const bfRes = resolveRealPathFollowingDangling(bindingsFile.trim());
    const bfPath = bfRes.ok ? bfRes.real : path.resolve(bindingsFile.trim());
    const runtimeDir = path.dirname(path.dirname(bfPath));
    const metafsDir = path.dirname(runtimeDir);
    if (path.basename(runtimeDir) === "runtime" && path.basename(metafsDir) === ".metafs") {
      return path.dirname(metafsDir);
    }
  }
  if (!startDir) return null;
  const startRes = resolveRealPathFollowingDangling(path.resolve(startDir));
  let cur = startRes.ok ? startRes.real : path.resolve(startDir);
  try {
    if (fs.existsSync(cur) && !fs.statSync(cur).isDirectory()) cur = path.dirname(cur);
  } catch {
    // keep resolved path
  }
  for (let walk = cur; ; ) {
    if (path.basename(walk) === "work") {
      const nodesDir = path.dirname(path.dirname(walk));
      const metafsDir = path.dirname(nodesDir);
      if (path.basename(nodesDir) === "nodes" && path.basename(metafsDir) === ".metafs") return path.dirname(metafsDir);
    }
    const parent = path.dirname(walk);
    if (parent === walk) break;
    walk = parent;
  }
  for (let walk = cur; ; ) {
    const base = path.basename(walk);
    const isBarrier = base === ".metafs" || (base === "nodes" && path.basename(path.dirname(walk)) === ".metafs");
    if (!isBarrier && fs.existsSync(path.join(walk, ".git"))) return walk;
    const parent = path.dirname(walk);
    if (parent === walk) break;
    walk = parent;
  }
  return null;
}

function computeJailRoots(jail) {
  const hostRoot = path.resolve(jail.host);
  const workRoot = path.resolve(jail.work);
  const hostReal = safeRealOrResolved(hostRoot);
  const workReal = safeRealOrResolved(workRoot);
  const hostMetafsRoot = path.join(hostRoot, ".metafs");
  const homeDir = process.env.HOME || os.homedir();
  const metafsHome = path.resolve(process.env.METAFS_HOME || path.join(homeDir || os.homedir(), ".metafs"));

  let nodesDirReal = null;
  let runtimeOwnRoot = null;
  let runtimeOwnReal = null;
  for (const [wPath, isReal] of [[workRoot, false], [workReal, true]]) {
    if (path.basename(wPath) !== "work") continue;
    const nodeDir = path.dirname(wPath);
    const maybeNodes = path.dirname(nodeDir);
    if (path.basename(maybeNodes) !== "nodes") continue;
    if (isReal) nodesDirReal = maybeNodes;
    const nodeSeg = jail.node || path.basename(nodeDir);
    if (nodeSeg && SAFE_NODE_ID_RE.test(nodeSeg) && !nodeSeg.includes("..")) {
      const rt = path.join(path.dirname(maybeNodes), "runtime", nodeSeg);
      if (isReal) runtimeOwnReal = rt;
      else runtimeOwnRoot = rt;
    }
  }

  return {
    hostRoot,
    hostReal,
    workRoot,
    workReal,
    hostGitRoot: path.join(hostRoot, ".git"),
    hostGitReal: path.join(hostReal, ".git"),
    hostMetafsRoot,
    hostMetafsReal: safeRealOrResolved(hostMetafsRoot),
    homeDir: homeDir ? path.resolve(homeDir) : "",
    homeReal: homeDir ? safeRealOrResolved(homeDir) : "",
    metafsHome,
    metafsHomeReal: safeRealOrResolved(metafsHome),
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
  const node = kv.node ?? "";
  const shim = kv.shim || "";
  if (!ws || !SAFE_WS_NAME_RE.test(ws) || ws.includes("..")) return null;
  if (!SAFE_NODE_ID_RE.test(node) || node.includes("..")) return null;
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
  if (!path.isAbsolute(host) || !path.isAbsolute(work) || host.includes("\0") || work.includes("\0")) return null;
  return { ws, node, shim, host: path.resolve(host), work: path.resolve(work) };
}

function getJailCachePath(conversationId) {
  const safeConvId = String(conversationId || "").replace(/[^A-Za-z0-9_-]/g, "");
  if (!safeConvId) return null;
  const cacheDir =
    process.env.METAFS_JAIL_CACHE_DIR ||
    (process.env.PLUGIN_DATA ? path.join(process.env.PLUGIN_DATA, "jail-cache") : path.join(os.tmpdir(), "metafs-jail-cache"));
  return path.join(cacheDir, `${safeConvId}.json`);
}

function writeJailCache(cachePath, record) {
  if (!cachePath) return;
  try {
    const cacheDir = path.dirname(cachePath);
    fs.mkdirSync(cacheDir, { recursive: true });
    const tmpPath = `${cachePath}.${process.pid}.tmp`;
    fs.writeFileSync(tmpPath, JSON.stringify(record), "utf8");
    fs.renameSync(tmpPath, cachePath);
    const entries = fs.readdirSync(cacheDir);
    if (entries.length > 32) {
      const cutoff = Date.now() - 24 * 60 * 60 * 1000;
      for (const name of entries) {
        if (!name.endsWith(".json") && !name.endsWith(".tmp")) continue;
        const full = path.join(cacheDir, name);
        try {
          const st = fs.statSync(full);
          if (st.isFile() && st.mtimeMs < cutoff) fs.unlinkSync(full);
        } catch {
          // ignore races
        }
      }
    }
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
    while (totalBytes < maxBytes && newlineCount < maxLines) {
      const buf = Buffer.allocUnsafe(Math.min(65536, maxBytes - totalBytes));
      const bytesRead = fs.readSync(fd, buf, 0, buf.length, totalBytes);
      if (bytesRead <= 0) break;
      const slice = buf.subarray(0, bytesRead);
      chunks.push(slice);
      totalBytes += bytesRead;
      for (let i = 0; i < slice.length; i += 1) {
        if (slice[i] === 0x0a) newlineCount += 1;
      }
    }
    return Buffer.concat(chunks).toString("utf8").split(/\r?\n/).filter((l) => l.length > 0).slice(0, maxLines);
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
            if (cached.invalid === true) return cached;
            return { ...cached, missingWork: !(typeof cached.work === "string" && cached.work && pathExistsSafe(cached.work)) };
          }
          if (cached.jailed === false) return null;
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
            reason: "MetaFS jail: malformed `[metafs-jail v1 ...]` birth marker (fail-closed) — re-provision workspace via `metafs_prepare_worker`.",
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
  if (sawTurnBoundary) writeJailCache(cachePath, { jailed: false });
  return null;
}

function isProtectedStateDb(realPath, roots) {
  if (!isInside(realPath, roots.metafsHomeReal)) return false;
  const base = path.basename(realPath);
  return base === "state.db" || base.startsWith("state.db-") || base === "resources.db" || base.startsWith("resources.db-");
}

function evaluatePath(raw, jail, roots, { writeMode = false, baseDir = roots.hostRoot } = {}) {
  if (typeof raw !== "string" || raw.length === 0) {
    return writeMode
      ? { deny: `MetaFS jail: empty write target path (fail-closed) — pass a path under \`${roots.workRoot}/\`.` }
      : { unchanged: true };
  }
  if (raw.includes("\0")) {
    return { deny: `MetaFS jail: NUL byte in path (fail-closed) — pass a valid UTF-8 path under \`${roots.workRoot}/\`.` };
  }
  const lexicalCand = path.isAbsolute(raw) ? path.resolve(raw) : path.resolve(baseDir, raw);
  if (isInside(lexicalCand, roots.hostGitRoot)) {
    return {
      deny: `MetaFS jail: blocked direct access to host \`.git\` path \`${fmtSnippet(raw)}\` — use \`run_command\` (\`git status\`/\`git diff\`/\`git log\`) or \`metafs diff ${jail.ws}@base..${jail.ws}\` instead.`,
    };
  }
  const candRealRes = resolveRealPathFollowingDangling(lexicalCand);
  if (!candRealRes.ok) return { deny: candRealRes.deny };
  const candReal = candRealRes.real;
  if (isInside(candReal, roots.hostGitReal)) {
    return {
      deny: `MetaFS jail: path \`${fmtSnippet(raw)}\` resolves into host \`.git\` (\`${fmtSnippet(candReal)}\`) — use \`run_command\` (\`git status\`/\`git diff\`/\`git log\`) instead.`,
    };
  }

  if (isInside(lexicalCand, roots.workRoot)) {
    if (!isInside(candReal, roots.workReal)) {
      return {
        deny: `MetaFS jail: symlink \`${fmtSnippet(raw)}\` resolves to \`${fmtSnippet(candReal)}\` outside workspace \`${roots.workRoot}\` — operate directly on files inside \`${roots.workRoot}/\`.`,
      };
    }
    return { unchanged: true, effective: lexicalCand };
  }
  if (isInside(candReal, roots.workReal)) return { unchanged: true, effective: lexicalCand };

  const inOwnRuntimeLex = Boolean(roots.runtimeOwnRoot && isInside(lexicalCand, roots.runtimeOwnRoot));
  const inOwnRuntimeReal = Boolean(roots.runtimeOwnReal && isInside(candReal, roots.runtimeOwnReal));
  if (inOwnRuntimeLex || inOwnRuntimeReal) {
    if (writeMode) {
      return {
        deny: `MetaFS jail: blocked write to read-only runtime bindings path \`${fmtSnippet(raw)}\` — \`bindings.json\` is read-only (\`0444\`); write files inside \`${roots.workRoot}/\` instead.`,
      };
    }
    if (roots.runtimeOwnReal && !isInside(candReal, roots.runtimeOwnReal)) {
      return {
        deny: `MetaFS jail: symlink \`${fmtSnippet(raw)}\` resolves outside workspace runtime directory — read \`bindings.json\` directly without symlinks.`,
      };
    }
    return { unchanged: true, effective: lexicalCand };
  }

  if (isInside(lexicalCand, roots.hostMetafsRoot) || isInside(candReal, roots.hostMetafsReal)) {
    return {
      deny: `MetaFS jail: blocked direct access to MetaFS internal path \`${fmtSnippet(raw)}\` — inspect state via \`metafs status ${jail.ws} --json\` and keep file operations under \`${roots.workRoot}/\`.`,
    };
  }

  if (isInside(lexicalCand, roots.hostRoot) || isInside(candReal, roots.hostReal)) {
    const rel = isInside(lexicalCand, roots.hostRoot)
      ? path.relative(roots.hostRoot, lexicalCand)
      : path.relative(roots.hostReal, candReal);
    const remapped = path.join(roots.workRoot, rel);
    const remappedRealRes = resolveRealPathFollowingDangling(remapped);
    if (!remappedRealRes.ok) return { deny: remappedRealRes.deny };
    if (!isInside(remappedRealRes.real, roots.workReal)) {
      return {
        deny: `MetaFS jail: remapped path \`${fmtSnippet(remapped)}\` resolves via symlink to \`${fmtSnippet(remappedRealRes.real)}\` outside \`${roots.workRoot}\` — edit files inside \`${roots.workRoot}/\` without escaping symlinks.`,
      };
    }
    return { remapped, effective: remapped };
  }

  if (writeMode) {
    return {
      deny: `MetaFS jail: blocked write to external path \`${fmtSnippet(raw)}\` outside workspace \`${roots.workRoot}\` — write all project and temporary files inside \`${roots.workRoot}/\`.`,
    };
  }
  if (roots.nodesDirReal && isInside(candReal, roots.nodesDirReal) && !isInside(candReal, roots.workReal)) {
    return {
      deny: `MetaFS jail: blocked read of sibling workspace path \`${fmtSnippet(raw)}\` — stay strictly inside your assigned workspace \`${roots.workRoot}/\`.`,
    };
  }
  if (isProtectedStateDb(candReal, roots)) {
    return {
      deny: `MetaFS jail: blocked direct read of MetaFS database \`${fmtSnippet(raw)}\` — query workspace state via \`metafs status ${jail.ws} --json\` instead.`,
    };
  }
  return { unchanged: true, effective: lexicalCand };
}

function remapAgyFastPath(raw, jail, roots, rawCwd, effectiveCwd, writeMode) {
  if (typeof raw !== "string" || raw.length === 0) {
    return writeMode
      ? { deny: `MetaFS jail: empty \`agy-fast\` path (fail-closed) — pass a path inside \`${roots.workRoot}/\`.` }
      : { unchanged: true };
  }
  if (raw.includes("\0")) {
    return { deny: `MetaFS jail: NUL byte in \`agy-fast\` path (fail-closed) — pass a valid path inside \`${roots.workRoot}/\`.` };
  }
  if (!path.isAbsolute(raw)) {
    const rawResolved = path.resolve(rawCwd, raw);
    const effResolved = path.resolve(effectiveCwd, raw);
    if (isInside(rawResolved, roots.hostGitRoot) || isInside(effResolved, roots.hostGitRoot)) {
      return {
        deny: `MetaFS jail: blocked \`agy-fast\` access to host \`.git\` via \`${fmtSnippet(raw)}\` — run read-only \`git\` via \`run_command\` instead.`,
      };
    }
    if (writeMode && !isInside(effResolved, roots.workRoot)) {
      return {
        deny: `MetaFS jail: relative \`agy-fast\` write path \`${fmtSnippet(raw)}\` escapes \`${roots.workRoot}\` — keep edit paths inside \`${roots.workRoot}/\`.`,
      };
    }
  }
  return evaluatePath(raw, jail, roots, { writeMode, baseDir: effectiveCwd });
}

// ---------------------------------------------------------------------------
// Unified Single-Pass Shell Lexer (quotes, $'...', $"...", $(...), ${...}, `...`, heredocs)
// ---------------------------------------------------------------------------

const ANSI_SINGLE_ESCAPES = { a: "\x07", b: "\b", e: "\x1b", E: "\x1b", f: "\f", n: "\n", r: "\r", t: "\t", v: "\v", "\\": "\\", "'": "'", '"': '"', "?": "?" };

function decodeAnsiCEscape(src, bsIdx) {
  if (bsIdx + 1 >= src.length) return { ok: false };
  const c = src[bsIdx + 1];
  if (Object.prototype.hasOwnProperty.call(ANSI_SINGLE_ESCAPES, c)) {
    return { ok: true, text: ANSI_SINGLE_ESCAPES[c], endIdx: bsIdx + 1 };
  }
  if (c === "x") {
    const hex1 = src.slice(bsIdx + 2, bsIdx + 4).match(/^[0-9a-fA-F]{1,2}/);
    if (!hex1) return { ok: true, text: "\\x", endIdx: bsIdx + 1 };
    const bytes = [];
    let cur = bsIdx;
    while (cur < src.length && src[cur] === "\\" && src[cur + 1] === "x") {
      const m = src.slice(cur + 2, cur + 4).match(/^[0-9a-fA-F]{1,2}/);
      if (!m) break;
      const b = parseInt(m[0], 16);
      if (b === 0) return { ok: false, fatal: true };
      bytes.push(b);
      cur += 2 + m[0].length;
    }
    return { ok: true, text: Buffer.from(bytes).toString("utf8"), endIdx: cur - 1 };
  }
  if (c >= "0" && c <= "7") {
    const m = src.slice(bsIdx + 1, bsIdx + 4).match(/^[0-7]{1,3}/);
    const b = parseInt(m[0], 8) & 0xff;
    return b === 0 ? { ok: false, fatal: true } : { ok: true, text: String.fromCharCode(b), endIdx: bsIdx + m[0].length };
  }
  if (c === "u" || c === "U") {
    const m = src.slice(bsIdx + 2, bsIdx + (c === "u" ? 6 : 10)).match(/^[0-9a-fA-F]+/);
    if (!m) return { ok: true, text: `\\${c}`, endIdx: bsIdx + 1 };
    const cp = parseInt(m[0], 16);
    if (cp === 0 || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) return { ok: false, fatal: true };
    return { ok: true, text: String.fromCodePoint(cp), endIdx: bsIdx + 1 + m[0].length };
  }
  if (c === "c") {
    if (bsIdx + 2 >= src.length || src[bsIdx + 2] === "'") return { ok: false };
    const cp = src.charCodeAt(bsIdx + 2) & 0x1f;
    return cp === 0 ? { ok: false, fatal: true } : { ok: true, text: String.fromCharCode(cp), endIdx: bsIdx + 2 };
  }
  return { ok: true, text: `\\${c}`, endIdx: bsIdx + 1 };
}

function scanBacktickSubst(src, openTickIdx) {
  let inner = "";
  for (let i = openTickIdx + 1; i < src.length; i += 1) {
    const ch = src[i];
    if (ch === "\\" && i + 1 < src.length) {
      const nx = src[i + 1];
      if (nx === "\\" || nx === "`" || nx === "$") inner += nx;
      else if (nx !== "\n") inner += ch + nx;
      i += 1;
      continue;
    }
    if (ch === "`") return { ok: true, inner, raw: src.slice(openTickIdx, i + 1), endIdx: i };
    inner += ch;
  }
  return { ok: false };
}

function scanBalancedDelimiter(src, openIdx, openCh, closeCh) {
  let depth = 1;
  let quote = null;
  let ansiC = false;
  let arithMinDepth = openCh === "(" && src[openIdx + 1] === "(" ? 1 : 0;
  const subs = [];
  const collectSubs = openCh === "{";
  const pendingHeredocs = [];
  for (let i = openIdx + 1; i < src.length; i += 1) {
    const ch = src[i];
    if (quote) {
      if ((quote === '"' || ansiC) && ch === "\\" && i + 1 < src.length) {
        i += 1;
      } else if (quote === '"' && ch === "$" && src[i + 1] === "(") {
        const sub = scanBalancedDelimiter(src, i + 1, "(", ")");
        if (!sub.ok) return { ok: false };
        if (collectSubs) subs.push(sub.inner);
        i = sub.endIdx;
      } else if (quote === '"' && ch === "`") {
        const bt = scanBacktickSubst(src, i);
        if (!bt.ok) return { ok: false };
        if (collectSubs) subs.push(bt.inner);
        i = bt.endIdx;
      } else if (ch === quote) {
        quote = null;
        ansiC = false;
      }
      continue;
    }
    if (openCh === "(" && (ch === "\n" || ch === "\r") && pendingHeredocs.length > 0) {
      let cursor = ch === "\r" && src[i + 1] === "\n" ? i + 2 : i + 1;
      for (const h of pendingHeredocs) {
        let found = false;
        while (cursor <= src.length) {
          const nl = src.indexOf("\n", cursor);
          const lineEnd = nl >= 0 ? nl : src.length;
          const rawLine = src.slice(cursor, lineEnd);
          const cleanLine = rawLine.endsWith("\r") ? rawLine.slice(0, -1) : rawLine;
          if ((h.stripTabs ? cleanLine.replace(/^\t+/, "") : cleanLine) === h.delim) {
            cursor = nl >= 0 ? lineEnd + 1 : src.length;
            found = true;
            break;
          }
          if (nl < 0) break;
          cursor = lineEnd + 1;
        }
        if (!found) return { ok: false };
      }
      pendingHeredocs.length = 0;
      i = cursor - 1;
      continue;
    }
    if (ch === "\\" && i + 1 < src.length) {
      i += 1;
    } else if (ch === "$" && (src[i + 1] === "'" || src[i + 1] === '"')) {
      quote = src[i + 1];
      ansiC = quote === "'";
      i += 1;
    } else if (ch === "'" || ch === '"') {
      quote = ch;
      ansiC = false;
    } else if (ch === "$" && src[i + 1] === "(") {
      const sub = scanBalancedDelimiter(src, i + 1, "(", ")");
      if (!sub.ok) return { ok: false };
      if (collectSubs) subs.push(sub.inner);
      i = sub.endIdx;
    } else if (ch === "`") {
      const bt = scanBacktickSubst(src, i);
      if (!bt.ok) return { ok: false };
      if (collectSubs) subs.push(bt.inner);
      i = bt.endIdx;
    } else if (openCh === "(" && arithMinDepth === 0 && ch === "<" && src[i + 1] === "<" && src[i + 2] !== "<") {
      let k = i + 2;
      let stripTabs = false;
      if (src[k] === "-" || src[k] === "~") {
        stripTabs = src[k] === "-";
        k += 1;
      }
      while (k < src.length && (src[k] === " " || src[k] === "\t")) k += 1;
      let delim = "";
      let delimValid = false;
      while (k < src.length) {
        const dc = src[k];
        if (
          dc === " " ||
          dc === "\t" ||
          dc === "\r" ||
          dc === "\n" ||
          dc === ";" ||
          dc === "&" ||
          dc === "|" ||
          dc === "<" ||
          dc === ">" ||
          dc === "(" ||
          dc === ")"
        ) {
          break;
        }
        if (dc === "'" || dc === '"') {
          const q = dc;
          delimValid = true;
          k += 1;
          while (k < src.length && src[k] !== q && src[k] !== "\n" && src[k] !== "\r") {
            if (q === '"' && src[k] === "\\" && k + 1 < src.length && (src[k + 1] === '"' || src[k + 1] === "\\" || src[k + 1] === "$" || src[k + 1] === "`")) {
              delim += src[k + 1];
              k += 2;
            } else {
              delim += src[k];
              k += 1;
            }
          }
          if (k >= src.length || src[k] !== q) return { ok: false };
          k += 1;
        } else if (dc === "\\" && k + 1 < src.length && src[k + 1] !== "\n" && src[k + 1] !== "\r") {
          delimValid = true;
          delim += src[k + 1];
          k += 2;
        } else {
          delimValid = true;
          delim += dc;
          k += 1;
        }
      }
      if (delimValid) {
        pendingHeredocs.push({ delim, stripTabs });
        i = k - 1;
      } else {
        i += 1;
      }
    } else if (openCh === "(" && ch === "#" && (i === openIdx + 1 || /[\s;&|(\r\n]/.test(src[i - 1]))) {
      while (i + 1 < src.length && src[i + 1] !== "\n" && src[i + 1] !== "\r") i += 1;
    } else if (openCh === "(" && arithMinDepth === 0 && ch === "(" && src[i + 1] === "(") {
      arithMinDepth = depth + 1;
      depth += 2;
      i += 1;
    } else if (ch === openCh) {
      depth += 1;
    } else if (ch === closeCh) {
      depth -= 1;
      if (arithMinDepth > 0 && depth < arithMinDepth) arithMinDepth = 0;
      if (depth === 0) {
        if (pendingHeredocs.length > 0) return { ok: false };
        return { ok: true, inner: src.slice(openIdx + 1, i), raw: src.slice(openIdx - 1, i + 1), subs, endIdx: i };
      }
    }
  }
  return { ok: false };
}

function scanDollarOrBacktick(src, idx) {
  const ch = src[idx];
  if (ch === "$" && src[idx + 1] === "(") {
    const sub = scanBalancedDelimiter(src, idx + 1, "(", ")");
    return sub.ok ? { ok: true, text: sub.raw, subs: [sub.inner], hasVar: false, endIdx: sub.endIdx } : { ok: false, error: "unclosed command substitution" };
  }
  if (ch === "$" && src[idx + 1] === "{") {
    const br = scanBalancedDelimiter(src, idx + 1, "{", "}");
    return br.ok ? { ok: true, text: br.raw, subs: br.subs, hasVar: true, endIdx: br.endIdx } : { ok: false, error: "unclosed brace expansion" };
  }
  if (ch === "$") {
    const hasVar = Boolean(src[idx + 1] && /[A-Za-z0-9_@*#?$!-]/.test(src[idx + 1]));
    return { ok: true, text: "$", subs: [], hasVar, endIdx: idx };
  }
  const bt = scanBacktickSubst(src, idx);
  return bt.ok ? { ok: true, text: bt.raw, subs: [bt.inner], hasVar: false, endIdx: bt.endIdx } : { ok: false, error: "unclosed backtick" };
}

function scanUnquotedHeredocExpansions(body) {
  const subs = [];
  let hasVar = false;
  for (let i = 0; i < body.length; i += 1) {
    const ch = body[i];
    if (ch === "\\" && i + 1 < body.length) {
      i += 1;
    } else if (ch === "$" || ch === "`") {
      const exp = scanDollarOrBacktick(body, i);
      if (!exp.ok) return { ok: false };
      if (exp.hasVar) hasVar = true;
      if (exp.subs.length > 0) subs.push(...exp.subs);
      i = exp.endIdx;
    }
  }
  return { ok: true, subs, hasExpansion: hasVar || subs.length > 0 };
}

export function lexShellCommand(rawCmd) {
  if (typeof rawCmd !== "string") return { ok: false, error: "non-string command" };
  if (rawCmd.includes("\0")) return { ok: false, fatal: true, error: "NUL byte in shell command" };
  const segments = [];
  const allSubstitutions = [];
  const pendingHeredocs = [];

  let segStart = 0;
  let opBefore = null;
  let words = [];
  let redirs = [];
  let segSubs = [];
  let segHeredocs = [];
  let subshellOpens = 0;
  let subshellCloses = 0;
  let liveSubshellDepth = 0;
  let groupOpens = [];
  let groupCloses = [];
  const liveGroups = [];
  let pendingRedir = null;
  let quote = null;
  let ansiC = false;

  let inWord = false;
  let val = "";
  let rawStart = -1;
  let quoted = false;
  let unquotedChars = 0;
  let hasVarExpansion = false;
  let hasCmdSubst = false;
  let hasLocaleQuote = false;
  let hasUnquotedBrace = false;
  let hasUnquotedGlob = false;
  let unquotedBraceOpen = false;
  let wordSubs = [];

  const resetWord = () => {
    inWord = false;
    val = "";
    rawStart = -1;
    quoted = false;
    unquotedChars = 0;
    hasVarExpansion = false;
    hasCmdSubst = false;
    hasLocaleQuote = false;
    hasUnquotedBrace = false;
    hasUnquotedGlob = false;
    unquotedBraceOpen = false;
    wordSubs = [];
  };

  const flushWord = (endIdx) => {
    if (!inWord) return;
    const wordStart = rawStart;
    const rawSlice = rawCmd.slice(wordStart, endIdx);
    const curSubs = wordSubs;
    const word = {
      value: val,
      raw: rawSlice,
      quoted,
      fullyQuoted: quoted && unquotedChars === 0,
      hasVarExpansion,
      hasCmdSubst,
      hasLocaleQuote,
      hasUnquotedBrace,
      hasUnquotedGlob,
      hasExpansion: hasVarExpansion || hasCmdSubst || hasLocaleQuote,
    };
    resetWord();
    if (pendingRedir) {
      if (curSubs.length > 0) segSubs.push(...curSubs);
      const redir = { op: pendingRedir.op, fd: pendingRedir.fd, target: word, isFdDup: false, dangling: false, afterCloses: groupCloses.length };
      redirs.push(redir);
      if (pendingRedir.op === "<<" || pendingRedir.op === "<<-") {
        segHeredocs.push({
          redir,
          delimiter: word.value,
          stripTabs: pendingRedir.op === "<<-",
          expandBody: !word.quoted && !rawSlice.includes("\\"),
          ownerSeg: null,
        });
      }
      pendingRedir = null;
      return;
    }
    const isPlain = !word.quoted && !word.hasExpansion && !rawSlice.includes("\\");
    let k = endIdx;
    while (k < rawCmd.length && (rawCmd[k] === " " || rawCmd[k] === "\t")) k += 1;
    const nx = rawCmd[k] || "";
    if (
      isPlain &&
      ((words.length === 0 && redirs.length === 0) || groupCloses.length > 0) &&
      (word.value === "fi" || word.value === "done" || word.value === "esac") &&
      liveGroups[liveGroups.length - 1] === word.value &&
      (word.value !== "esac" || (nx !== ")" && nx !== "|"))
    ) {
      liveGroups.pop();
      groupCloses.push("{");
      return;
    }
    if (groupCloses.length > 0) {
      flushSegment(wordStart, ";");
      segStart = wordStart;
    }
    if (curSubs.length > 0) segSubs.push(...curSubs);
    if (
      isPlain &&
      redirs.length === 0 &&
      (word.value === "if" || word.value === "while" || word.value === "until" || word.value === "for" || word.value === "select" || word.value === "case") &&
      words.every((w) => !w.quoted && (SHELL_CONTROL_KEYWORDS.has(w.value) || w.value === "time")) &&
      nx &&
      !/[)|;&<>]/.test(nx) &&
      ((word.value !== "for" && word.value !== "select" && word.value !== "case") || (nx !== "\n" && nx !== "\r"))
    ) {
      groupOpens.push("{");
      liveGroups.push(word.value === "if" ? "fi" : word.value === "case" ? "esac" : "done");
    }
    words.push(word);
  };

  const flushSegment = (endIdx, nextOp) => {
    flushWord(endIdx);
    if (pendingRedir) {
      redirs.push({ op: pendingRedir.op, fd: pendingRedir.fd, target: null, isFdDup: false, dangling: true, afterCloses: groupCloses.length });
      pendingRedir = null;
    }
    const raw = rawCmd.slice(segStart, endIdx).trim();
    if (words.length > 0 || redirs.length > 0 || subshellOpens > 0 || subshellCloses > 0 || groupOpens.length > 0 || groupCloses.length > 0 || raw.length > 0) {
      if (segments.length > 0 && segments[segments.length - 1].opAfter === null) {
        segments[segments.length - 1].opAfter = opBefore;
      }
      const segObj = {
        raw,
        opBefore,
        opAfter: nextOp,
        subshellOpens,
        subshellCloses,
        groupOpens,
        groupCloses,
        words,
        tokens: words.map((w) => w.value),
        redirs,
        substitutions: segSubs,
      };
      segments.push(segObj);
      for (const h of segHeredocs) {
        h.ownerSeg = segObj;
        pendingHeredocs.push(h);
      }
    } else if (segments.length > 0 && nextOp !== null) {
      segments[segments.length - 1].opAfter = nextOp;
    }
    opBefore = nextOp;
    words = [];
    redirs = [];
    segSubs = [];
    segHeredocs = [];
    subshellOpens = 0;
    subshellCloses = 0;
    groupOpens = [];
    groupCloses = [];
  };

  for (let i = 0; i < rawCmd.length; i += 1) {
    const ch = rawCmd[i];
    if (quote) {
      if (quote === "'" && !ansiC) {
        const closeIdx = rawCmd.indexOf("'", i);
        if (closeIdx < 0) return { ok: false, error: "unclosed quote" };
        if (closeIdx > i) val += rawCmd.slice(i, closeIdx);
        i = closeIdx;
        quote = null;
      } else if (quote === "'" && ansiC) {
        if (ch === "\\") {
          const dec = decodeAnsiCEscape(rawCmd, i);
          if (!dec.ok) return { ok: false, fatal: Boolean(dec.fatal), error: "NUL or invalid ANSI-C escape" };
          val += dec.text;
          i = dec.endIdx;
        } else if (ch === "'") {
          quote = null;
          ansiC = false;
        } else {
          let j = i + 1;
          while (j < rawCmd.length && rawCmd[j] !== "\\" && rawCmd[j] !== "'") j += 1;
          val += rawCmd.slice(i, j);
          i = j - 1;
        }
      } else if (ch === "\\" && i + 1 < rawCmd.length) {
        const nx = rawCmd[i + 1];
        if (nx !== "\n") val += nx === '"' || nx === "\\" || nx === "$" || nx === "`" ? nx : ch + nx;
        i += 1;
      } else if (ch === '"') {
        quote = null;
      } else if (ch === "$" || ch === "`") {
        const exp = scanDollarOrBacktick(rawCmd, i);
        if (!exp.ok) return { ok: false, error: exp.error };
        val += exp.text;
        if (exp.hasVar) hasVarExpansion = true;
        if (exp.subs.length > 0) {
          hasCmdSubst = true;
          wordSubs.push(...exp.subs);
          allSubstitutions.push(...exp.subs);
        }
        i = exp.endIdx;
      } else {
        let j = i + 1;
        while (j < rawCmd.length) {
          const c2 = rawCmd.charCodeAt(j);
          if (c2 === 34 || c2 === 92 || c2 === 36 || c2 === 96) break;
          j += 1;
        }
        val += rawCmd.slice(i, j);
        i = j - 1;
      }
      continue;
    }

    if (ch === "\\" && rawCmd[i + 1] === "\n") {
      i += 1;
      continue;
    }
    if (ch === "\\") {
      if (i + 1 >= rawCmd.length) return { ok: false, error: "trailing backslash" };
      if (!inWord) {
        inWord = true;
        rawStart = i;
      }
      val += rawCmd[i + 1];
      unquotedChars += 1;
      i += 1;
      continue;
    }
    if (ch === "#" && !inWord) {
      while (i + 1 < rawCmd.length && rawCmd[i + 1] !== "\n" && rawCmd[i + 1] !== "\r") i += 1;
      continue;
    }
    if (ch === "\n" || ch === "\r") {
      flushSegment(i, "\n");
      if (pendingHeredocs.length > 0) {
        let cursor = ch === "\r" && rawCmd[i + 1] === "\n" ? i + 2 : i + 1;
        for (const h of pendingHeredocs) {
          const bodyStart = cursor;
          let found = false;
          while (cursor <= rawCmd.length) {
            const nl = rawCmd.indexOf("\n", cursor);
            const lineEnd = nl >= 0 ? nl : rawCmd.length;
            const rawLine = rawCmd.slice(cursor, lineEnd);
            const cleanLine = rawLine.endsWith("\r") ? rawLine.slice(0, -1) : rawLine;
            if ((h.stripTabs ? cleanLine.replace(/^\t+/, "") : cleanLine) === h.delimiter) {
              const body = rawCmd.slice(bodyStart, cursor);
              h.redir.heredocBody = body;
              h.redir.heredocQuoted = !h.expandBody;
              if (h.expandBody) {
                const hdExp = scanUnquotedHeredocExpansions(body);
                if (!hdExp.ok) return { ok: false, error: "unclosed substitution in heredoc" };
                h.redir.heredocHasExpansion = hdExp.hasExpansion;
                if (hdExp.subs.length > 0) {
                  h.ownerSeg.substitutions.push(...hdExp.subs);
                  allSubstitutions.push(...hdExp.subs);
                }
              }
              cursor = nl >= 0 ? lineEnd + 1 : rawCmd.length;
              found = true;
              break;
            }
            if (nl < 0) break;
            cursor = lineEnd + 1;
          }
          if (!found) return { ok: false, error: "unclosed heredoc" };
        }
        pendingHeredocs.length = 0;
        i = cursor - 1;
        segStart = cursor;
        continue;
      }
      while (i + 1 < rawCmd.length && (rawCmd[i + 1] === "\n" || rawCmd[i + 1] === "\r")) i += 1;
      segStart = i + 1;
      continue;
    }
    const cc = rawCmd.charCodeAt(i);
    if (cc === 32 || cc === 9 || cc === 12 || cc === 11) {
      flushWord(i);
      continue;
    }
    if (ch === "$" && (rawCmd[i + 1] === "'" || rawCmd[i + 1] === '"')) {
      if (!inWord) {
        inWord = true;
        rawStart = i;
      }
      quoted = true;
      quote = rawCmd[i + 1];
      ansiC = quote === "'";
      if (quote === '"') {
        hasLocaleQuote = true;
        hasVarExpansion = true;
      }
      i += 1;
      continue;
    }
    if (ch === "'" || ch === '"') {
      if (!inWord) {
        inWord = true;
        rawStart = i;
      }
      quoted = true;
      quote = ch;
      ansiC = false;
      continue;
    }
    if (ch === "$" || ch === "`") {
      if (!inWord) {
        inWord = true;
        rawStart = i;
      }
      const exp = scanDollarOrBacktick(rawCmd, i);
      if (!exp.ok) return { ok: false, error: exp.error };
      val += exp.text;
      unquotedChars += exp.text.length;
      if (exp.hasVar) hasVarExpansion = true;
      if (exp.subs.length > 0) {
        hasCmdSubst = true;
        wordSubs.push(...exp.subs);
        allSubstitutions.push(...exp.subs);
      }
      i = exp.endIdx;
      continue;
    }

    if (ch === "&" && rawCmd[i + 1] === ">") {
      flushWord(i);
      const isAppend = rawCmd[i + 2] === ">";
      pendingRedir = { op: isAppend ? "&>>" : "&>", fd: "&" };
      i += isAppend ? 2 : 1;
      continue;
    }
    if (ch === "&") {
      const isAnd = rawCmd[i + 1] === "&";
      flushSegment(i, isAnd ? "&&" : "&");
      if (isAnd) i += 1;
      segStart = i + 1;
      continue;
    }
    if (ch === "|") {
      const nx = rawCmd[i + 1];
      const op = nx === "|" ? "||" : nx === "&" ? "|&" : "|";
      flushSegment(i, op);
      if (op.length === 2) i += 1;
      segStart = i + 1;
      continue;
    }
    if (ch === ";") {
      const isDouble = rawCmd[i + 1] === ";";
      flushSegment(i, isDouble ? ";;" : ";");
      if (isDouble) i += 1;
      segStart = i + 1;
      continue;
    }
    if (ch === ">" || ch === "<") {
      let fd = "";
      if (inWord && !quoted && !hasVarExpansion && !hasCmdSubst && /^[0-9]+$/.test(val)) {
        fd = val;
        resetWord();
      } else {
        flushWord(i);
      }
      let op = ch;
      if (ch === ">" && (rawCmd[i + 1] === ">" || rawCmd[i + 1] === "&" || rawCmd[i + 1] === "|")) {
        op = ch + rawCmd[i + 1];
        i += 1;
      } else if (ch === "<" && rawCmd[i + 1] === "<") {
        if (rawCmd[i + 2] === "<" || rawCmd[i + 2] === "-") {
          op = `<<${rawCmd[i + 2]}`;
          i += 2;
        } else {
          op = "<<";
          i += 1;
        }
      } else if (ch === "<" && (rawCmd[i + 1] === "&" || rawCmd[i + 1] === ">")) {
        op = ch + rawCmd[i + 1];
        i += 1;
      }
      if ((op === ">&" || op === "<&") && rawCmd[i + 1] && /[0-9-]/.test(rawCmd[i + 1])) {
        let j = i + 1;
        while (j < rawCmd.length && /[0-9-]/.test(rawCmd[j])) j += 1;
        const dup = rawCmd.slice(i + 1, j);
        redirs.push({
          op,
          fd,
          target: { value: dup, raw: dup, quoted: false, fullyQuoted: false, hasVarExpansion: false, hasCmdSubst: false, hasLocaleQuote: false, hasUnquotedBrace: false, hasUnquotedGlob: false, hasExpansion: false },
          isFdDup: true,
          dangling: false,
          afterCloses: groupCloses.length,
        });
        i = j - 1;
        continue;
      }
      pendingRedir = { op, fd };
      continue;
    }
    if (ch === "(") {
      if (inWord && rawCmd[i + 1] === ")") {
        flushWord(i);
        i += 1;
        flushSegment(i, "()");
        segStart = i + 1;
        continue;
      }
      if (!(!inWord && words.length === 0 && redirs.length === 0 && groupCloses.length === 0 && !pendingRedir)) {
        flushSegment(i, "(");
        segStart = i + 1;
      }
      subshellOpens += 1;
      liveSubshellDepth += 1;
      groupOpens.push("(");
      liveGroups.push("(");
      continue;
    }
    if (ch === ")") {
      flushWord(i);
      if (liveSubshellDepth > 0 && liveGroups[liveGroups.length - 1] !== "esac") {
        subshellCloses += 1;
        liveSubshellDepth -= 1;
        while (liveGroups.length > 0) {
          const g = liveGroups.pop();
          groupCloses.push(g === "(" ? "(" : "{");
          if (g === "(") break;
        }
      } else {
        flushSegment(i, ")");
        segStart = i + 1;
      }
      continue;
    }
    if (
      !inWord &&
      !pendingRedir &&
      ch === "{" &&
      (i + 1 >= rawCmd.length || /\s/.test(rawCmd[i + 1])) &&
      (groupCloses.length > 0 || (redirs.length === 0 && words.every((w) => !w.quoted && (SHELL_CONTROL_KEYWORDS.has(w.value) || w.value === "time"))))
    ) {
      if (groupCloses.length > 0) {
        flushSegment(i, ";");
        segStart = i + 1;
      }
      groupOpens.push("{");
      liveGroups.push("{");
      continue;
    }
    if (
      !inWord &&
      !pendingRedir &&
      ((words.length === 0 && redirs.length === 0) || groupCloses.length > 0) &&
      ch === "}" &&
      liveGroups[liveGroups.length - 1] === "{" &&
      (i + 1 >= rawCmd.length || /[\s;&|)<>}\r\n]/.test(rawCmd[i + 1]))
    ) {
      liveGroups.pop();
      groupCloses.push("{");
      continue;
    }

    if (!inWord) {
      inWord = true;
      rawStart = i;
      if (ch === "~") hasVarExpansion = true;
    } else if (ch === "~" && (val.endsWith("=") || val.endsWith(":"))) {
      hasVarExpansion = true;
    }
    if (ch === "{") {
      unquotedBraceOpen = true;
      val += ch;
      unquotedChars += 1;
      continue;
    }
    if (ch === "}") {
      if (unquotedBraceOpen) hasUnquotedBrace = true;
      val += ch;
      unquotedChars += 1;
      continue;
    }
    if (ch === "*" || ch === "?" || ch === "[") {
      hasUnquotedGlob = true;
      val += ch;
      unquotedChars += 1;
      continue;
    }
    if (ch === "~") {
      val += ch;
      unquotedChars += 1;
      continue;
    }
    let j = i + 1;
    while (j < rawCmd.length) {
      const c2 = rawCmd.charCodeAt(j);
      if (
        c2 <= 32 ||
        c2 === 34 || // "
        c2 === 36 || // $
        c2 === 38 || // &
        c2 === 39 || // '
        c2 === 40 || // (
        c2 === 41 || // )
        c2 === 42 || // *
        c2 === 59 || // ;
        c2 === 60 || // <
        c2 === 62 || // >
        c2 === 63 || // ?
        c2 === 91 || // [
        c2 === 92 || // \
        c2 === 96 || // `
        c2 === 123 || // {
        c2 === 124 || // |
        c2 === 125 || // }
        c2 === 126 // ~
      ) {
        break;
      }
      j += 1;
    }
    const chunk = j === i + 1 ? ch : rawCmd.slice(i, j);
    val += chunk;
    unquotedChars += j - i;
    i = j - 1;
  }

  if (quote !== null) return { ok: false, error: "unclosed quote" };
  flushSegment(rawCmd.length, null);
  if (pendingHeredocs.length > 0) return { ok: false, error: "unclosed heredoc" };
  return { ok: true, segments, substitutions: allSubstitutions };
}

// ---------------------------------------------------------------------------
// Pre-compiled Path Guarding & Stdin Filter Allowlists
// ---------------------------------------------------------------------------

const allowMaskReCache = new Map();
const forbiddenReCache = new Map();
const homeRelReCache = new Map();

function cachedMapGet(map, key, factory) {
  let entry = map.get(key);
  if (!entry) {
    if (map.size >= 256) map.clear();
    entry = factory(key);
    map.set(key, entry);
  }
  return entry;
}

function compileAllowMaskEntry(dir) {
  return cachedMapGet(allowMaskReCache, dir, (d) => {
    const esc = escapeRegExp(d);
    return {
      dir: d,
      wholeRe: new RegExp(`${esc}(?:\\/(?:(?!:\\/|:[~$]).)*|(?=$|:))`, "g"),
      streamRe: new RegExp(`${esc}(?:\\/(?:(?!:\\/|:[~$])[^\\s'";&|)<>}\`])*|(?=$|[\\s'";&|)<>:,}\`]))`, "g"),
    };
  });
}

function maskAllowedDirs(text, guardCfg, { wholeToken = false } = {}) {
  if (!text || !text.includes("/")) return text;
  let masked = text;
  const allowed = guardCfg.allowMasks;
  for (const entry of guardCfg.allowMaskEntries) {
    if (!masked.includes(entry.dir)) continue;
    masked = masked.replace(wholeToken ? entry.wholeRe : entry.streamRe, (span) => {
      const normalized = path.posix.normalize(path.resolve(span));
      const matchedAllow = allowed.find((a) => a && isInside(normalized, a));
      if (!matchedAllow) return "__METAFS_ESCAPE__";
      const rel = path.relative(matchedAllow, normalized);
      if (rel && /(?:^|\/)(?:\.metafs|ro-gitdir)(?:\/|$)/.test(rel)) return "__METAFS_WORK__/.metafs";
      return "__METAFS_WORK__";
    });
  }
  return masked;
}

const pathBoundaryRe = (dir) => new RegExp(`(?:^|[\\s'"=:,;&|(<])${escapeRegExp(dir)}(?=$|[\\s/'";&|)<>:,}])`);
const homePrefixedRelRe = (rel) => new RegExp(`(?:~|\\$HOME|\\$\\{HOME\\})\\/${escapeRegExp(rel)}(?=$|[\\s/'";&|)<>:,}])`);

const hasControlPlaneKeyword = (s) => Boolean(s && (s.includes(".metafs") || s.includes("ro-gitdir")));

const SLASH_QUALIFIED_CONTROL_PLANE_RE =
  /(?:\/\.metafs(?:$|[\/\s'"&|;:,)>])|(?:^|[\s'"=:,;&|(<])(?:-[A-Za-z]+)?\.metafs\/|\/ro-gitdir(?:$|[\/\s'"&|;:,)>])|(?:^|[\s'"=:,;&|(<])(?:-[A-Za-z]+)?ro-gitdir\/)/;

const BARE_CONTROL_PLANE_RE =
  /(?:(?:^|[\/\s'"=:,;&|(<])(?:\.metafs|ro-gitdir)|(?:^|[\s'"=:,;&|(<])-[A-Za-z]+(?:\.metafs|ro-gitdir))(?:$|[\/\s'"&|;:,)>])/;

const RG_VALUE_SHORT_FLAGS = wordSet("f g t T A B C m M E j r");
const GREP_VALUE_SHORT_FLAGS = wordSet("f m A B C d D");
const GIT_GREP_VALUE_SHORT_FLAGS = wordSet("f A B C m O");
const SEARCH_VALUE_LONG_FLAGS = wordSet(
  "--file --ignore-file --pre --exclude-from --after-context --before-context --context --max-count --max-columns --max-depth --maxdepth --devices --directories --threads --num-threads --glob --iglob --type --type-not --type-add --type-clear --include --exclude --exclude-dir --color --colour --colors --label --context-separator --field-context-separator --field-match-separator --path-separator --sort --sortr --encoding --dfa-size-limit --regex-size-limit --hostname-bin --hyperlink-format --replace --binary-files --open-files-in-pager"
);

function analyzeSearchArgs(tokens, startArgIdx, shortValueFlags) {
  const patternIndices = new Set();
  let hasExplicitPattern = false;
  let hasExternalFileFlag = false;
  let malformed = false;
  let afterDoubleDash = false;
  const positionalIndices = [];

  for (let i = startArgIdx; i < tokens.length; i += 1) {
    const tok = tokens[i];
    if (!afterDoubleDash) {
      if (tok === "--") {
        afterDoubleDash = true;
        continue;
      }
      if (tok === "-e" || tok === "--regexp") {
        hasExplicitPattern = true;
        if (i + 1 >= tokens.length) malformed = true;
        else patternIndices.add(++i);
        continue;
      }
      if (tok.startsWith("--regexp=")) {
        hasExplicitPattern = true;
        patternIndices.add(i);
        continue;
      }
      if (tok === "-f" || tok === "--file" || tok.startsWith("--file=") || tok === "--pre" || tok.startsWith("--pre=") || tok === "--exclude-from" || tok.startsWith("--exclude-from=")) {
        hasExternalFileFlag = true;
        if (tok === "-f" || tok === "--file") hasExplicitPattern = true;
        if (!tok.includes("=")) {
          if (i + 1 >= tokens.length) malformed = true;
          else i += 1;
        }
        continue;
      }
      if (tok.startsWith("--")) {
        if (!tok.includes("=") && SEARCH_VALUE_LONG_FLAGS.has(tok)) {
          if (i + 1 >= tokens.length) malformed = true;
          else i += 1;
        }
        continue;
      }
      if (tok.startsWith("-") && tok.length > 1) {
        for (let c = 1; c < tok.length; c += 1) {
          const ch = tok[c];
          if (ch === "e") {
            hasExplicitPattern = true;
            if (c + 1 < tok.length) patternIndices.add(i);
            else if (i + 1 >= tokens.length) malformed = true;
            else patternIndices.add(++i);
            break;
          }
          if (ch === "f") {
            hasExternalFileFlag = true;
            hasExplicitPattern = true;
            if (c === tok.length - 1) {
              if (i + 1 >= tokens.length) malformed = true;
              else i += 1;
            }
            break;
          }
          if (shortValueFlags.has(ch)) {
            if (c === tok.length - 1) {
              if (i + 1 >= tokens.length) malformed = true;
              else i += 1;
            }
            break;
          }
        }
        continue;
      }
    }
    positionalIndices.push(i);
  }
  if (!hasExplicitPattern && positionalIndices.length > 0) patternIndices.add(positionalIndices[0]);
  const fileTargetCount = hasExplicitPattern ? positionalIndices.length : Math.max(0, positionalIndices.length - 1);
  return { patternIndices, hasExternalFileFlag, malformed, fileTargetCount };
}

function collectMessageFlagWordIndices(words, startArgIdx) {
  const msgIndices = new Set();
  for (let i = startArgIdx; i < words.length; i += 1) {
    const tok = words[i].value;
    if (tok === "--") break;
    if (tok === "-m" || tok === "--message") {
      if (i + 1 < words.length) msgIndices.add(++i);
    } else if (tok.startsWith("--message=") || (tok.startsWith("-m") && tok.length > 2)) {
      msgIndices.add(i);
    }
  }
  return msgIndices;
}

function collectTitleBodyFlagWordIndices(words, startArgIdx) {
  const textIndices = new Set();
  for (let i = startArgIdx; i < words.length; i += 1) {
    const tok = words[i].value;
    if (tok === "--") break;
    if (tok === "-t" || tok === "--title" || tok === "-b" || tok === "--body" || tok === "-m" || tok === "--message") {
      if (i + 1 < words.length) textIndices.add(++i);
    } else if (
      tok.startsWith("--title=") ||
      tok.startsWith("--body=") ||
      tok.startsWith("--message=") ||
      (!tok.startsWith("--") && (tok.startsWith("-t") || tok.startsWith("-b") || tok.startsWith("-m")) && tok.length > 2)
    ) {
      textIndices.add(i);
    }
  }
  return textIndices;
}

function hasNoUnsafeSinkRedirs(seg) {
  for (const r of seg.redirs) {
    if (r.dangling || typeof r.heredocBody === "string") return false;
  }
  return true;
}

function hasOnlySafePassthroughRedirs(seg, roots) {
  for (const r of seg.redirs) {
    if (r.dangling || typeof r.heredocBody === "string") return false;
    if (r.isFdDup) continue;
    if (!r.target || r.target.hasExpansion) return false;
    const tv = r.target.value;
    if (/[*?[\]{}]/.test(tv)) return false;
    if (tv === "/dev/null") continue;
    if (path.isAbsolute(tv) && (isInside(tv, roots.workRoot) || isInside(tv, roots.workReal))) {
      const realRes = resolveRealPathFollowingDangling(tv);
      if (realRes.ok && isInside(realRes.real, roots.workReal)) continue;
    }
    return false;
  }
  return true;
}

function hasUnsafeWrapperOption(tokens, endIdx) {
  for (let i = 0; i < endIdx; i += 1) {
    const t = tokens[i];
    if (t === "-C" || t === "-S" || t === "--chdir" || t === "--split-string" || t.startsWith("--chdir=") || t.startsWith("--split-string=") || ((t.startsWith("-C") || t.startsWith("-S")) && t.length > 2)) {
      return true;
    }
  }
  return false;
}

const SAFE_WC_LONG = wordSet("--lines --bytes --chars --words --max-line-length");
const SAFE_UNIQ_LONG = wordSet("--count --repeated --unique --ignore-case --zero-terminated");
const SAFE_SORT_LONG = wordSet("--unique --reverse --numeric-sort --human-numeric-sort --version-sort --general-numeric-sort --ignore-case --dictionary-order --ignore-leading-blanks --month-sort --check --stable --zero-terminated");
const SAFE_SORT_VAL = wordSet("-k -t -S --key --field-separator --buffer-size --parallel");
const SAFE_JQ_LONG = wordSet("--raw-output --compact-output --null-input --raw-input --slurp --exit-status --join-output --tab --ascii-output --monochrome-output --unbuffered --sort-keys");

function isSafeSedReadonlyScript(script) {
  let stripped = "";
  for (let i = 0; i < script.length; i += 1) {
    const ch = script[i];
    if (ch === "/" && (i === 0 || /[\s;,!{}]/.test(script[i - 1]))) {
      i += 1;
      while (i < script.length && script[i] !== "/") {
        if (script[i] === "\\" && i + 1 < script.length) i += 2;
        else i += 1;
      }
      if (i >= script.length) return false;
      continue;
    }
    if (ch === "s" && (i === 0 || /[0-9$,+~!\s;{}]/.test(script[i - 1])) && script[i + 1] && !/\s/.test(script[i + 1])) {
      const delim = script[i + 1];
      i += 2;
      for (let part = 0; part < 2; part += 1) {
        while (i < script.length && script[i] !== delim) {
          if (script[i] === "\\" && i + 1 < script.length) i += 2;
          else i += 1;
        }
        if (i >= script.length) return false;
        if (part === 0) i += 1;
      }
      while (i + 1 < script.length && /[A-Za-z0-9]/.test(script[i + 1])) {
        if (!/[gpIimM0-9]/.test(script[i + 1])) return false;
        i += 1;
      }
      stripped += "p";
      continue;
    }
    stripped += ch;
  }
  return /^[0-9$,+~!\s;{}pdPDnNhHgGx=qQ]*$/.test(stripped);
}

function isSafeStdinPipeFilter(seg, roots, { allowValidatedFileSinks = false } = {}) {
  if (!seg || seg.substitutions.length > 0) return false;
  if (allowValidatedFileSinks ? !hasNoUnsafeSinkRedirs(seg) : !hasOnlySafePassthroughRedirs(seg, roots)) return false;
  const tokens = seg.words.map((w) => w.value);
  if (tokens.length === 0) return false;
  const idx = peelCommandWrappers(tokens);
  if (idx >= tokens.length || hasUnsafeWrapperOption(tokens, idx) || getShellCommandArg(tokens, idx) !== null) return false;

  const base = path.basename(tokens[idx]);
  const args = tokens.slice(idx + 1);
  if (allowValidatedFileSinks && base === "tee") {
    for (let i = 0; i < args.length; i += 1) {
      const a = args[i];
      if (a === "--") break;
      if (
        a === "-" ||
        /^-[aip]+$/.test(a) ||
        a === "--append" ||
        a === "--ignore-interrupts" ||
        /^--output-error(?:=(?:warn|warn-nopipe|exit|exit-nopipe))?$/.test(a)
      ) {
        continue;
      }
      if (a.startsWith("-")) return false;
    }
    return true;
  }
  if (base === "true" || base === "false") return args.length === 0;
  if (base === "cat") return args.every((a) => a === "-" || /^-[nbseEtTvAu]+$/.test(a));
  if (base === "wc") return args.every((a) => a === "-" || /^-[clmwL]+$/.test(a) || SAFE_WC_LONG.has(a));
  if (base === "nl") return args.every((a) => a === "-" || /^-(?:[bht][atn]|n(?:ln|rn|rz))$/.test(a));
  if (base === "uniq") return args.every((a) => a === "-" || /^-[cdiu]+$/.test(a) || SAFE_UNIQ_LONG.has(a));
  if (base === "tr") return args.length >= 1 && args.length <= 4;

  if (base === "head" || base === "tail") {
    for (let i = 0; i < args.length; i += 1) {
      const a = args[i];
      if (a === "-" || /^-[qvz]+$/.test(a) || a === "--quiet" || a === "--silent" || a === "--verbose" || a === "--zero-terminated") continue;
      if (/^-[0-9]+$/.test(a) || /^-[nc][+-]?[0-9]+[bkmGTPEZY0-9]*$/i.test(a) || /^--(?:lines|bytes)=[+-]?[0-9]+[bkmGTPEZY0-9]*$/i.test(a)) continue;
      if ((a === "-n" || a === "-c" || a === "--lines" || a === "--bytes") && i + 1 < args.length && /^[+-]?[0-9]+[bkmGTPEZY0-9]*$/i.test(args[i + 1])) {
        i += 1;
        continue;
      }
      return false;
    }
    return true;
  }
  if (base === "sort") {
    for (let i = 0; i < args.length; i += 1) {
      const a = args[i];
      if (a === "-" || /^-[bcdfghiMnrsuzV]+$/.test(a) || SAFE_SORT_LONG.has(a) || /^--(?:key|field-separator|buffer-size|parallel)=/.test(a)) continue;
      if (SAFE_SORT_VAL.has(a) && i + 1 < args.length) {
        i += 1;
        continue;
      }
      return false;
    }
    return true;
  }
  if (base === "cut") {
    for (let i = 0; i < args.length; i += 1) {
      const a = args[i];
      if (a === "-" || /^-[nsz]+$/.test(a) || /^-[bcdf].+/.test(a) || /^--(?:bytes|characters|delimiter|fields|output-delimiter)=/.test(a)) continue;
      if ((a === "-b" || a === "-c" || a === "-d" || a === "-f" || a === "--bytes" || a === "--characters" || a === "--delimiter" || a === "--fields" || a === "--output-delimiter") && i + 1 < args.length) {
        i += 1;
        continue;
      }
      return false;
    }
    return true;
  }
  if (base === "jq") {
    let positional = 0;
    for (let i = 0; i < args.length; i += 1) {
      const a = args[i];
      if (a === "--") {
        positional += args.length - (i + 1);
        break;
      }
      if (/^-[cnrRsSejtabMu]+$/.test(a) || SAFE_JQ_LONG.has(a)) continue;
      if (a === "--indent" && i + 1 < args.length) {
        i += 1;
        continue;
      }
      if ((a === "--arg" || a === "--argjson") && i + 2 < args.length) {
        i += 2;
        continue;
      }
      if (a.startsWith("-")) return false;
      positional += 1;
    }
    return positional <= 1;
  }
  if (base === "grep" || base === "egrep" || base === "fgrep" || base === "rg") {
    const info = analyzeSearchArgs(args, 0, base === "rg" ? RG_VALUE_SHORT_FLAGS : GREP_VALUE_SHORT_FLAGS);
    return !info.malformed && !info.hasExternalFileFlag && info.fileTargetCount === 0;
  }
  if (base === "sed") return isSafeSedQuietArgs(args).ok;
  return false;
}

function hasSafeDownstreamPipeChain(allSegments, segIdx, roots) {
  for (let k = segIdx; k < allSegments.length - 1; k += 1) {
    const op = allSegments[k].opAfter;
    if (op !== "|" && op !== "|&") break;
    if (!isSafeStdinPipeFilter(allSegments[k + 1], roots, { allowValidatedFileSinks: true })) return false;
  }
  return true;
}

function isSafeSedQuietArgs(args) {
  let hasQuiet = false;
  let hasExplicitExpr = false;
  let positional = 0;
  const scripts = [];
  for (let i = 0; i < args.length; i += 1) {
    const a = args[i];
    if (a === "--") {
      for (let k = i + 1; k < args.length; k += 1) {
        positional += 1;
        scripts.push(args[k]);
      }
      break;
    }
    if (
      a === "-i" ||
      a.startsWith("-i") ||
      a === "--in-place" ||
      a.startsWith("--in-place=") ||
      a === "-f" ||
      a.startsWith("-f") ||
      a === "--file" ||
      a.startsWith("--file=")
    ) {
      return { ok: false };
    }
    if (a === "-n" || a === "--quiet" || a === "--silent") {
      hasQuiet = true;
    } else if ((a === "-e" || a === "--expression") && i + 1 < args.length) {
      hasExplicitExpr = true;
      scripts.push(args[++i]);
    } else if (a.startsWith("--expression=")) {
      hasExplicitExpr = true;
      scripts.push(a.slice("--expression=".length));
    } else if (a.startsWith("-") && a.length > 1) {
      if (!/^-[nEr]+(?:e.*)?$/.test(a) && !/^-[Ern]*e/.test(a)) return { ok: false };
      if (a.includes("n")) hasQuiet = true;
      const ePos = a.indexOf("e");
      if (ePos > 0) {
        hasExplicitExpr = true;
        if (ePos + 1 < a.length) scripts.push(a.slice(ePos + 1));
        else if (i + 1 < args.length) scripts.push(args[++i]);
        else return { ok: false };
      }
    } else if (a.startsWith("-")) {
      return { ok: false };
    } else {
      positional += 1;
      scripts.push(a);
    }
  }
  const stdinOnly = hasQuiet && (hasExplicitExpr ? positional === 0 : positional === 1) && scripts.every(isSafeSedReadonlyScript);
  return { ok: stdinOnly };
}

function isBenignDataHeredocSink(base, seg, allSegments, segIdx, roots) {
  if (!hasSafeDownstreamPipeChain(allSegments, segIdx, roots)) return false;
  const tokens = seg.tokens;
  const cmdIdx = peelCommandWrappers(tokens);
  if (cmdIdx >= tokens.length || hasUnsafeWrapperOption(tokens, cmdIdx) || getShellCommandArg(tokens, cmdIdx) !== null) {
    return false;
  }
  const args = tokens.slice(cmdIdx + 1);
  if (args.some((a) => a.startsWith("--files0-from"))) return false;
  if (base === "cat" || base === "tee") return true;
  if (base === "wc" || base === "head" || base === "tail" || base === "nl" || base === "uniq" || base === "sort" || base === "cut" || base === "tr") {
    return true;
  }
  if (base === "grep" || base === "egrep" || base === "fgrep" || base === "rg") {
    const info = analyzeSearchArgs(args, 0, base === "rg" ? RG_VALUE_SHORT_FLAGS : GREP_VALUE_SHORT_FLAGS);
    return !info.malformed;
  }
  if (base === "sed") return isSafeSedQuietArgs(args).ok;
  if (base === "git") {
    const subIdx = findGitSubcommandIndex(tokens, cmdIdx);
    return subIdx >= 0 && tokens[subIdx] === "commit";
  }
  return false;
}

function classifyBenignTextWordIndices(seg, allSegments, segIdx, roots) {
  const empty = { patternIndices: new Set(), textIndices: new Set() };
  const tokens = seg.words.map((w) => w.value);
  let cmdIdx = peelCommandWrappers(tokens);
  if (cmdIdx >= tokens.length || getShellCommandArg(tokens, cmdIdx) !== null) return empty;
  let base = path.basename(tokens[cmdIdx]);
  if (base === "metafs") {
    let subIdx = cmdIdx + 1;
    while (subIdx < tokens.length && (tokens[subIdx] === "--json" || tokens[subIdx] === "--dry-run")) subIdx += 1;
    if (subIdx < tokens.length && tokens[subIdx] === "snap") {
      return { patternIndices: new Set(), textIndices: collectMessageFlagWordIndices(seg.words, subIdx + 1) };
    }
    const sepIdx = tokens.indexOf("--", subIdx + 1);
    if (sepIdx < 0 || sepIdx + 1 >= tokens.length) return empty;
    cmdIdx = sepIdx + 1 + peelCommandWrappers(tokens.slice(sepIdx + 1));
    if (cmdIdx >= tokens.length || getShellCommandArg(tokens, cmdIdx) !== null) return empty;
    base = path.basename(tokens[cmdIdx]);
  }
  if (base === "rg") return { patternIndices: analyzeSearchArgs(tokens, cmdIdx + 1, RG_VALUE_SHORT_FLAGS).patternIndices, textIndices: new Set() };
  if (base === "grep" || base === "egrep" || base === "fgrep") {
    return { patternIndices: analyzeSearchArgs(tokens, cmdIdx + 1, GREP_VALUE_SHORT_FLAGS).patternIndices, textIndices: new Set() };
  }
  if (base === "git") {
    const subIdx = findGitSubcommandIndex(tokens, cmdIdx);
    if (subIdx >= 0 && tokens[subIdx] === "grep") {
      return { patternIndices: analyzeSearchArgs(tokens, subIdx + 1, GIT_GREP_VALUE_SHORT_FLAGS).patternIndices, textIndices: new Set() };
    }
    if (
      subIdx >= 0 &&
      (tokens[subIdx] === "commit" || tokens[subIdx] === "tag" || tokens[subIdx] === "notes" || tokens[subIdx] === "merge")
    ) {
      return { patternIndices: new Set(), textIndices: collectMessageFlagWordIndices(seg.words, subIdx + 1) };
    }
    return empty;
  }
  if (base === "gh") {
    let subIdx = cmdIdx + 1;
    while (subIdx < tokens.length && (tokens[subIdx] === "-R" || tokens[subIdx] === "--repo")) subIdx += 2;
    if (subIdx < tokens.length && tokens[subIdx].startsWith("--repo=")) subIdx += 1;
    if (subIdx < tokens.length && (tokens[subIdx] === "pr" || tokens[subIdx] === "issue")) {
      return { patternIndices: new Set(), textIndices: collectTitleBodyFlagWordIndices(seg.words, subIdx + 1) };
    }
    return empty;
  }
  if (base === "echo" || base === "printf") {
    if (!hasSafeDownstreamPipeChain(allSegments, segIdx, roots)) return empty;
    if (base === "printf") {
      for (let i = cmdIdx + 1; i < tokens.length; i += 1) {
        if (tokens[i] === "--") break;
        if (tokens[i] === "-v" || tokens[i].startsWith("-v")) return empty;
      }
    }
    const textIndices = new Set();
    for (let i = cmdIdx + 1; i < seg.words.length; i += 1) textIndices.add(i);
    return { patternIndices: new Set(), textIndices };
  }
  return empty;
}

function buildShellGuardConfig(roots, extra = {}) {
  const normList = (arr) => [...new Set(arr.filter((p) => typeof p === "string" && p.length > 1 && p !== path.sep).map((p) => path.resolve(p)))];
  const uniqueWorkOnlyMasks = normList([roots.workRoot, roots.workReal, ...(Array.isArray(extra.extraWorkRoots) ? extra.extraWorkRoots : [])]).sort((a, b) => b.length - a.length);
  const runtimeOnlyRoots = normList([roots.runtimeOwnRoot, roots.runtimeOwnReal, ...(Array.isArray(extra.extraRuntimeRoots) ? extra.extraRuntimeRoots : [])]);
  const uniqueAllowMasks = normList([...uniqueWorkOnlyMasks, ...runtimeOnlyRoots]).sort((a, b) => b.length - a.length);
  const uniqueHostCandidates = normList([roots.hostRoot, roots.hostReal, ...(Array.isArray(extra.extraHostRoots) ? extra.extraHostRoots : [])]);

  const forbiddenLiterals = [
    ...uniqueHostCandidates,
    roots.hostMetafsRoot,
    roots.hostMetafsReal,
    ...uniqueHostCandidates.map((h) => path.join(h, ".metafs")),
    roots.nodesDirReal,
    roots.metafsHome,
    roots.metafsHomeReal,
  ];
  if (roots.homeDir) {
    const pluginsDir = path.join(roots.homeDir, ".gemini", "config", "plugins");
    forbiddenLiterals.push(pluginsDir, safeRealOrResolved(pluginsDir));
  }
  if (process.env.PLUGIN_ROOT && path.resolve(process.env.PLUGIN_ROOT) !== path.sep) forbiddenLiterals.push(path.resolve(process.env.PLUGIN_ROOT));
  if (process.env.METAFS_JAIL_CACHE_DIR && path.resolve(process.env.METAFS_JAIL_CACHE_DIR) !== path.sep) forbiddenLiterals.push(path.resolve(process.env.METAFS_JAIL_CACHE_DIR));
  const uniqueForbiddenLiterals = normList(forbiddenLiterals);

  const homeRelEntries = [
    { label: "~/.metafs", re: cachedMapGet(homeRelReCache, ".metafs", homePrefixedRelRe) },
    { label: "~/.gemini/config/plugins", re: cachedMapGet(homeRelReCache, ".gemini/config/plugins", homePrefixedRelRe) },
  ];
  for (const base of [roots.homeDir, roots.homeReal].filter(Boolean)) {
    for (const target of uniqueHostCandidates) {
      if (!isInside(target, base)) continue;
      const rel = path.relative(base, target);
      if (rel && !rel.startsWith("..")) {
        homeRelEntries.push({ label: `~/${rel}`, re: cachedMapGet(homeRelReCache, rel, homePrefixedRelRe) });
      }
    }
  }

  const preserveInitialCwd = extra.preserveInitialCwd === true;
  let initialCwd = roots.workRoot ? path.resolve(roots.workRoot) : "";
  if (typeof extra.initialCwd === "string" && extra.initialCwd.trim()) {
    const candCwd = path.resolve(extra.initialCwd.trim());
    const candReal = safeRealOrResolved(candCwd);
    if (preserveInitialCwd || uniqueWorkOnlyMasks.some((w) => isInside(candCwd, w) || isInside(candReal, w))) {
      initialCwd = candCwd;
    }
  }

  return {
    workOnlyMasks: uniqueWorkOnlyMasks,
    allowMasks: uniqueAllowMasks,
    allowMaskEntries: uniqueAllowMasks.map(compileAllowMaskEntry),
    runtimeOnlyRoots,
    hostCandidates: uniqueHostCandidates,
    forbiddenLiterals: uniqueForbiddenLiterals,
    forbiddenEntries: uniqueForbiddenLiterals.map((lit) => cachedMapGet(forbiddenReCache, lit, (l) => ({ lit: l, re: pathBoundaryRe(l) }))),
    homeRelEntries,
    safeTmpRoots: new Set(["/tmp", "/private/tmp", os.tmpdir(), safeRealOrResolved(os.tmpdir())].filter(Boolean).map((p) => path.resolve(p))),
    initialCwd,
    preserveInitialCwd,
    wsLabel: extra.wsLabel || "",
  };
}

function findHardForbiddenMatch(maskedText, guardCfg, exemptBenignText = false) {
  if (!maskedText) return null;
  if (maskedText.includes("__METAFS_ESCAPE__")) return "path traversal escaping workspace root";
  if (maskedText.includes("__METAFS_WORK__") && /__METAFS_WORK__[^\s;&|)<>:`]*\/\.\.(?:\/|$)/.test(maskedText)) {
    return "`..` traversal above workspace `work_path`";
  }
  for (const entry of guardCfg.forbiddenEntries) {
    if (maskedText.includes(entry.lit) && entry.re.test(maskedText)) return entry.lit;
  }
  if (maskedText.includes("metafs-jail-cache")) return "metafs-jail-cache";
  if (maskedText.includes("METAFS_HOME") && /\$METAFS_HOME\b|\$\{METAFS_HOME\}/.test(maskedText)) return "$METAFS_HOME";
  if (!exemptBenignText) {
    if (maskedText.includes("~") || maskedText.includes("HOME")) {
      for (const entry of guardCfg.homeRelEntries) {
        if (entry.re.test(maskedText)) return entry.label;
      }
    }
    if (hasControlPlaneKeyword(maskedText) && SLASH_QUALIFIED_CONTROL_PLANE_RE.test(maskedText)) {
      return "MetaFS control-plane path (.metafs / ro-gitdir)";
    }
  }
  return null;
}

function isSafeBenignWord(word, { allowUnquoted = false } = {}) {
  if (
    !word ||
    (!allowUnquoted && !word.quoted) ||
    word.hasVarExpansion ||
    word.hasLocaleQuote ||
    word.hasUnquotedGlob ||
    word.hasUnquotedBrace
  ) {
    return false;
  }
  const checkVal = word.hasCmdSubst ? replaceCmdSubstSpans(word.value, "__METAFS_CMDSUB__") : word.value;
  return !/(?:^|[\/\s'"=:,;&|(<])\.\.(?:$|[\/\s'"&|;:,)>])/.test(checkVal);
}

const DOTDOT_PATH_SEG_RE = /(?:^|\/)\.\.(?:\/|$)/;

function staysInsideAllowedWorkspace(lexPath, realPath, guardCfg, isWriteRedir = false) {
  if (guardCfg.workOnlyMasks.some((w) => isInside(lexPath, w)) && guardCfg.workOnlyMasks.some((w) => isInside(realPath, w))) {
    return true;
  }
  return Boolean(
    !isWriteRedir &&
      guardCfg.runtimeOnlyRoots.length > 0 &&
      guardCfg.runtimeOnlyRoots.some((rt) => isInside(lexPath, rt)) &&
      guardCfg.runtimeOnlyRoots.some((rt) => isInside(realPath, rt))
  );
}

function resolvePathComponentsReal(targetPath, baseDir, guardCfg = null, isWriteRedir = false) {
  const isAbs = path.isAbsolute(targetPath);
  const startRes = resolveRealPathFollowingDangling(isAbs ? path.sep : baseDir);
  if (!startRes.ok) return startRes;
  let curReal = startRes.real;
  let curLex = isAbs ? path.sep : path.resolve(baseDir);
  let enteredAllowed = Boolean(guardCfg && staysInsideAllowedWorkspace(curLex, curReal, guardCfg, isWriteRedir));
  for (const part of targetPath.split("/")) {
    if (!part || part === ".") continue;
    if (part === "..") {
      curReal = path.dirname(curReal);
      curLex = path.dirname(curLex);
      if (enteredAllowed && guardCfg && !staysInsideAllowedWorkspace(curLex, curReal, guardCfg, isWriteRedir)) {
        return { escaped: true };
      }
      continue;
    }
    curLex = path.join(curLex, part);
    const nextRes = resolveRealPathFollowingDangling(path.join(curReal, part));
    if (!nextRes.ok) return nextRes;
    curReal = nextRes.real;
    if (!enteredAllowed && guardCfg && staysInsideAllowedWorkspace(curLex, curReal, guardCfg, isWriteRedir)) {
      enteredAllowed = true;
    }
  }
  return { ok: true, lex: curLex, real: curReal };
}

function checkSingleAbsPath(absCandidate, guardCfg, isWriteRedir = false) {
  if (!absCandidate || !absCandidate.startsWith("/")) return null;
  const startedInAllowed = guardCfg.allowMasks.some((a) => absCandidate === a || absCandidate.startsWith(`${a}/`));
  const normalizedLex = path.posix.normalize(path.resolve(absCandidate));
  if (DOTDOT_PATH_SEG_RE.test(absCandidate)) {
    const walkRes = resolvePathComponentsReal(absCandidate, path.sep, guardCfg, isWriteRedir);
    if (!walkRes.ok || walkRes.escaped) return absCandidate;
    if (startedInAllowed && !staysInsideAllowedWorkspace(normalizedLex, walkRes.real, guardCfg, isWriteRedir)) {
      return absCandidate;
    }
  }
  const realRes = resolveRealPathFollowingDangling(absCandidate);
  if (!realRes.ok) return absCandidate;
  if (startedInAllowed && !staysInsideAllowedWorkspace(normalizedLex, realRes.real, guardCfg, isWriteRedir)) {
    return absCandidate;
  }
  if (isWriteRedir && guardCfg.runtimeOnlyRoots.some((rt) => isInside(realRes.real, rt))) return absCandidate;
  const maskedReal = maskAllowedDirs(realRes.real, guardCfg, { wholeToken: true });
  return findHardForbiddenMatch(maskedReal, guardCfg) ? absCandidate : null;
}

const EMBEDDED_FILE_URI_RE = /(?:^|[\s'"`=(,:;\[\{])(file:[^\s'"`),;\]\}]+)/gi;

function parseFileUriLocalPath(str) {
  if (typeof str !== "string" || !str.includes(":") || !/^file:/i.test(str)) return null;
  let rest = str.slice(5).replace(/[?#].*$/, "");
  if (!rest || rest === ":memory:") return null;
  if (rest.startsWith("//")) {
    if (/^\/\/localhost(?=\/|$)/i.test(rest)) rest = rest.slice("//localhost".length) || "/";
    else if (rest.startsWith("///")) rest = rest.slice(2);
    else return null;
  }
  if (rest.includes("%")) {
    try {
      rest = decodeURIComponent(rest);
    } catch {
      // keep raw slice on invalid percent sequence
    }
  }
  return rest || null;
}

function extractAllFileUriLocalPaths(str) {
  if (typeof str !== "string" || !str.includes(":") || !/file:/i.test(str)) return [];
  const direct = parseFileUriLocalPath(str);
  if (direct) return [direct];
  const out = [];
  EMBEDDED_FILE_URI_RE.lastIndex = 0;
  let m;
  while ((m = EMBEDDED_FILE_URI_RE.exec(str)) !== null) {
    const p = parseFileUriLocalPath(m[1]);
    if (p && !out.includes(p)) out.push(p);
  }
  return out;
}

function checkResolvedAbsCandidate(rawTokenVal, guardCfg, isWriteRedir = false) {
  if (typeof rawTokenVal !== "string" || !rawTokenVal || (!rawTokenVal.includes("/") && !rawTokenVal.includes("%"))) return null;
  for (const uriPath of extractAllFileUriLocalPaths(rawTokenVal)) {
    if (uriPath.startsWith("/")) {
      const hit = checkSingleAbsPath(uriPath, guardCfg, isWriteRedir);
      if (hit) return hit;
    }
  }
  const eq = rawTokenVal.indexOf("=");
  const absPart = rawTokenVal.startsWith("/")
    ? rawTokenVal
    : eq > 0 && rawTokenVal[eq + 1] === "/"
      ? rawTokenVal.slice(eq + 1)
      : /^-[A-Za-z]\//.test(rawTokenVal)
        ? rawTokenVal.slice(2)
        : null;
  if (absPart) {
    if (absPart.includes(":/")) {
      for (const piece of absPart.split(":")) {
        if (piece.startsWith("/") && checkSingleAbsPath(piece, guardCfg, isWriteRedir)) return piece;
      }
      if (DOTDOT_PATH_SEG_RE.test(absPart) && checkSingleAbsPath(absPart, guardCfg, isWriteRedir)) return absPart;
      return null;
    }
    const hit = checkSingleAbsPath(absPart, guardCfg, isWriteRedir);
    if (hit) return hit;
    if (absPart.includes(":")) {
      for (const piece of absPart.split(":")) {
        if (piece.startsWith("/") && checkSingleAbsPath(piece, guardCfg, isWriteRedir)) return piece;
      }
    }
    return null;
  }
  if (rawTokenVal.includes(":/")) {
    const rhs = eq > 0 && !rawTokenVal.slice(0, eq).includes("?") ? rawTokenVal.slice(eq + 1) : rawTokenVal;
    for (const piece of rhs.split(":")) {
      const pUri = parseFileUriLocalPath(`file:${piece}`);
      const cand = piece.startsWith("/") ? piece.replace(/[?#].*$/, "") : pUri && pUri.startsWith("/") ? pUri : null;
      if (cand && checkSingleAbsPath(cand, guardCfg, isWriteRedir)) return cand;
    }
  }
  return null;
}

const BOUNDED_DOTDOT_SPAN_RE =
  /(?:^|[\s'"`=(,:;\[\{])((?:[A-Za-z0-9_.-]+\/)*\.\.(?:\/[^\s'"`),;\]\}?#]*)*)(?=$|[\s'"`),;\]\}?#])/g;

function extractDotDotCandidates(rawVal) {
  if (typeof rawVal !== "string" || (!rawVal.includes("..") && !(rawVal.includes("%") && /file:/i.test(rawVal)))) {
    return [];
  }
  const cands = [];
  const pushCand = (c) => {
    if (c && DOTDOT_PATH_SEG_RE.test(c) && !cands.includes(c)) cands.push(c);
  };

  for (const uriPath of extractAllFileUriLocalPaths(rawVal)) {
    pushCand(uriPath);
  }

  if (DOTDOT_PATH_SEG_RE.test(rawVal) && !/[='"`();[\]{}?#]/.test(rawVal) && !rawVal.includes(":")) {
    pushCand(rawVal);
  }
  if (/^-[A-Za-z](?=\.\.(?:\/|$)|\/)/.test(rawVal)) {
    pushCand(rawVal.slice(2).replace(/[?#].*$/, ""));
  }
  const eq = rawVal.indexOf("=");
  if (eq > 0 && !rawVal.slice(0, eq).includes("?")) {
    const rhs = rawVal.slice(eq + 1);
    const rhsUri = parseFileUriLocalPath(rhs);
    if (rhsUri) pushCand(rhsUri);
    else if (DOTDOT_PATH_SEG_RE.test(rhs) && !/['"`();[\]{}?#]/.test(rhs) && !rhs.includes(":")) {
      pushCand(rhs);
    }
  }
  if (rawVal.includes("..")) {
    BOUNDED_DOTDOT_SPAN_RE.lastIndex = 0;
    let m;
    while ((m = BOUNDED_DOTDOT_SPAN_RE.exec(rawVal)) !== null) {
      pushCand(m[1]);
    }
  }
  return cands;
}

function checkDotDotCandidates(rawVal, cwdSet, guardCfg, isWriteRedir = false) {
  const cands = extractDotDotCandidates(rawVal);
  if (cands.length === 0) return null;
  if (!cwdSet || cwdSet.length === 0) return cands[0];
  for (const cand of cands) {
    for (const simCwd of cwdSet) {
      const walkRes = resolvePathComponentsReal(cand, simCwd, guardCfg, isWriteRedir);
      if (!walkRes.ok || walkRes.escaped || !staysInsideAllowedWorkspace(walkRes.lex, walkRes.real, guardCfg, isWriteRedir)) {
        return cand;
      }
      const maskedReal = maskAllowedDirs(walkRes.real, guardCfg, { wholeToken: true });
      if (findHardForbiddenMatch(maskedReal, guardCfg)) return cand;
    }
  }
  return null;
}

function expandSimpleBraces(str, maxOut = 16) {
  const open = str.indexOf("{");
  if (open < 0 || (open > 0 && str[open - 1] === "$")) return { list: [str], overflow: false };
  let depth = 0;
  let close = -1;
  const parts = [];
  let segStart = open + 1;
  for (let i = open; i < str.length; i += 1) {
    if (str[i] === "{") depth += 1;
    else if (str[i] === "}") {
      depth -= 1;
      if (depth === 0) {
        parts.push(str.slice(segStart, i));
        close = i;
        break;
      }
    } else if (str[i] === "," && depth === 1) {
      parts.push(str.slice(segStart, i));
      segStart = i + 1;
    }
  }
  if (close < 0 || parts.length < 2) return { list: [str], overflow: false };
  const out = [];
  for (const p of parts) {
    const sub = expandSimpleBraces(`${str.slice(0, open)}${p}${str.slice(close + 1)}`, maxOut);
    if (sub.overflow) return { list: out, overflow: true };
    for (const item of sub.list) {
      out.push(item);
      if (out.length > maxOut) return { list: out, overflow: true };
    }
  }
  return { list: out, overflow: false };
}

function expandWordVariants(word, varMap, roots, oldPwdSet) {
  if (!word) return { variants: [] };
  if (word.hasLocaleQuote) return { denyLabel: word.raw || word.value };
  let baseVal = word.value;
  if (word.hasCmdSubst) {
    baseVal = replaceCmdSubstSpans(baseVal, "__METAFS_CMDSUB__");
  }
  let seeds = [baseVal];
  if (word.hasCmdSubst && baseVal.includes("..") && baseVal.includes("__METAFS_CMDSUB__")) {
    seeds.push(baseVal.replace(/__METAFS_CMDSUB__/g, "."));
  }
  if (word.hasUnquotedGlob && baseVal.includes("[.]")) {
    const normClass = baseVal.replace(/\[\.\]/g, ".");
    if (normClass !== baseVal) seeds.push(normClass);
  }
  if (word.hasUnquotedBrace) {
    const next = [];
    for (const s of seeds) {
      const br = expandSimpleBraces(s, 16);
      if (br.overflow && s.includes("..")) return { denyLabel: word.raw || s };
      next.push(...br.list);
    }
    seeds = next.slice(0, 16);
  }
  if (word.hasVarExpansion) {
    const expanded = [];
    const rawAllowsLeadingTilde = !word.raw || (word.raw[0] !== "'" && word.raw[0] !== '"' && word.raw[0] !== "\\");
    const homeDir = getEffectiveHomeDir(roots);
    for (const s of seeds) {
      if (/(?:^|[=:])~-(?=$|[/:])/.test(s)) {
        if (!oldPwdSet || oldPwdSet.length === 0) return { denyLabel: word.raw || s };
        for (const op of oldPwdSet) expanded.push(s.replace(/(^|[=:])~-(?=$|[/:])/g, `$1${op}`));
      }
      let cur = s.replace(/(^|[=:])~\+(?=$|[/:])/g, "$1.");
      if (homeDir && /(?:^|[=:])~(?=$|[/:])/.test(cur)) {
        cur = cur.replace(/(^|[=:])~(?=$|[/:])/g, (orig, prefix) => (prefix || rawAllowsLeadingTilde ? `${prefix}${homeDir}` : orig));
      }
      if (cur.includes("$OLDPWD") || cur.includes("${OLDPWD}")) {
        if (!oldPwdSet || oldPwdSet.length === 0) return { denyLabel: word.raw || s };
        for (const op of oldPwdSet) expanded.push(cur.replace(/\$\{OLDPWD\}|\$OLDPWD\b/g, op));
      }
      cur = cur.replace(/\$\{PWD\}|\$PWD\b/g, ".");
      if (cur.includes("${")) {
        let hadUnknownParam = false;
        const paramDef = cur.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-|-|:=|=|:\+|\+|:\?|\?)([^}]*)\}/g, (orig, n, defVal) => {
          const v = lookupTrackedOrEnvPathVar(n, varMap, roots);
          if (v !== undefined) return v;
          hadUnknownParam = true;
          return defVal;
        });
        if (hadUnknownParam && paramDef !== cur) expanded.push(paramDef);
        const paramDot = cur.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)(?:(?::-|-|:=|=|:\+|\+|:\?|\?)([^}]*))?\}/g, (_m, n, d) => {
          const v = lookupTrackedOrEnvPathVar(n, varMap, roots);
          if (v !== undefined) return v;
          if (n === "METAFS_HOME") return _m;
          return d !== undefined ? d : ".";
        });
        if (paramDot !== cur) expanded.push(paramDot);
        cur = cur.replace(/\$\{([A-Za-z_][A-Za-z0-9_]*)(?:(?::-|-|:=|=|%%?)([^}]*))?\}/g, (orig, n, arg, offset, full) => {
          const v = lookupTrackedOrEnvPathVar(n, varMap, roots);
          const isTrim = full.slice(offset + 2 + n.length).startsWith("%");
          if (v !== undefined) return isTrim && arg === "/" ? v.replace(/\/+$/, "") : v;
          if (!isTrim && n !== "METAFS_HOME" && arg !== undefined && arg.length > 0) return arg;
          return orig;
        });
      }
      if (/\$[A-Za-z_]/.test(cur)) {
        cur = cur.replace(/\$([A-Za-z_][A-Za-z0-9_]*)/g, (m, n) => {
          const v = lookupTrackedOrEnvPathVar(n, varMap, roots);
          return v !== undefined ? v : m;
        });
        if (cur.includes("..") && /\$[A-Za-z_]/.test(cur)) {
          expanded.push(cur.replace(/\$([A-Za-z_][A-Za-z0-9_]*)/g, (m, n) => (n === "METAFS_HOME" ? m : ".")));
        }
      }
      expanded.push(cur);
    }
    seeds = [...new Set(expanded)].slice(0, 16);
  }
  return { variants: seeds };
}

function recordSegmentAssignments(seg, varMap, roots = null) {
  let startIdx = 0;
  while (startIdx < seg.words.length && !seg.words[startIdx].quoted && SHELL_CONTROL_KEYWORDS.has(seg.words[startIdx].value)) {
    startIdx += 1;
  }
  const first = seg.words[startIdx]?.value;
  if (!first) return;
  const isDecl = first === "export" || first === "local" || first === "readonly" || first === "typeset" || first === "declare";
  if (!isDecl && !first.includes("=")) return;
  for (let i = isDecl ? startIdx + 1 : startIdx; i < seg.words.length; i += 1) {
    const w = seg.words[i];
    const rawVal = w.value;
    if (!rawVal.includes("=")) {
      if (isDecl) continue;
      break;
    }
    const m = rawVal.match(/^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
    if (!m) {
      if (isDecl) continue;
      break;
    }
    let rhs = w.hasCmdSubst ? replaceCmdSubstSpans(m[2], "__METAFS_CMDSUB__") : m[2];
    const eqPos = w.raw ? w.raw.indexOf("=") : -1;
    const rawRhs = eqPos >= 0 ? w.raw.slice(eqPos + 1) : "";
    rhs = expandKnownPathVarsAndTilde(rhs, { varMap, roots, hasCmdSubst: false, rawSlice: rawRhs });
    varMap.set(m[1], rhs);
  }
}

function extractSegmentChdirHints(tokens, cmdIdx) {
  const dirs = [];
  for (let i = 0; i < cmdIdx; i += 1) {
    const t = tokens[i];
    if ((t === "-C" || t === "--chdir") && i + 1 < cmdIdx) dirs.push(tokens[++i]);
    else if (t.startsWith("--chdir=")) dirs.push(t.slice("--chdir=".length));
    else if (t.startsWith("-C") && t.length > 2) dirs.push(t.slice(2));
  }
  if (cmdIdx < tokens.length) {
    const base = path.basename(tokens[cmdIdx]);
    if (base === "git") dirs.push(...inspectGitInvocation(tokens, cmdIdx).repoHints);
    else if (base === "tar" || base === "make" || base === "gmake" || base === "ninja") {
      for (let i = cmdIdx + 1; i < tokens.length; i += 1) {
        const t = tokens[i];
        if (t === "--") break;
        if ((t === "-C" || t === "--directory") && i + 1 < tokens.length) dirs.push(tokens[++i]);
        else if (t.startsWith("--directory=")) dirs.push(t.slice("--directory=".length));
        else if (t.startsWith("-C") && t.length > 2) dirs.push(t.slice(2));
      }
    }
  }
  return dirs;
}

function isForbiddenExternalChdirTarget(dirPath, roots, guardCfg) {
  const resolved = path.resolve(dirPath);
  const real = safeRealOrResolved(resolved);
  if (guardCfg.workOnlyMasks.some((w) => isInside(resolved, w) || isInside(real, w))) return false;
  if (guardCfg.safeTmpRoots.has(resolved) || guardCfg.safeTmpRoots.has(real)) return false;
  return [...guardCfg.hostCandidates, roots.metafsHome, roots.metafsHomeReal]
    .filter(Boolean)
    .some((target) => isInside(target, resolved) || isInside(target, real));
}

function formatShellGuardDeny(detail, roots, guardCfg) {
  const workHint = roots.workRoot || guardCfg.initialCwd || "work";
  const statusCmd = guardCfg.wsLabel ? `metafs status ${guardCfg.wsLabel} --json` : "metafs ls --json";
  return `MetaFS guardrail: ${detail} — use workspace-relative paths inside \`${workHint}/\` (or \`${workHint}/<file>\`) and query MetaFS state via \`${statusCmd}\`.`;
}

function mayNeedTokenPathScan(val) {
  return (
    val.includes("/") ||
    val.includes("..") ||
    val.includes("~") ||
    val.includes("$") ||
    val.includes(".metafs") ||
    val.includes("ro-gitdir") ||
    val.includes("metafs-jail-cache") ||
    val.includes("HOME") ||
    (val.includes("%") && val.includes(":") && /file:/i.test(val))
  );
}

const HOST_CWD_BLOCKED_BINS = wordSet("git cargo npm pnpm yarn bun zig make gmake cmake ninja pytest python python3 node rm mv cp dd install patch tar unzip zip touch truncate chmod chown sed perl ruby");
const URL_SCHEME_RE = /^[A-Za-z][A-Za-z0-9+.-]*:\/\//;
const OUT_CWD_REL_FILE_EXT_RE =
  /\.(?:db|sqlite|sqlite3|wal|shm|journal|json|ya?ml|toml|lock|log|txt|md|sql|csv|tsv|xml|html|css|mj?s|cj?s|ts|tsx|jsx|py|zig|rs|go|c|cc|cpp|h|hpp|sh|tar|gz|zip)(?:-[A-Za-z0-9]+)?$/i;
const KNOWN_PATH_EQ_LHS_RE =
  /^(?:--(?:db|database|db-path|file|output|out|input|config|cfg|log|logfile|init|path|dir|sqlite)|of|if|DB|DB_PATH|DATABASE|SQLITE_DB)$/i;

function extractOutCwdRelCandidates(val, isRedir) {
  if (!val || path.isAbsolute(val) || val === "/dev/null") return [];
  const directFileUri = parseFileUriLocalPath(val);
  if (directFileUri) {
    return path.isAbsolute(directFileUri) || directFileUri === "/dev/null" ? [] : [directFileUri];
  }
  if (URL_SCHEME_RE.test(val)) return [];
  if (isRedir) return [val];
  if (val === "__METAFS_CMDSUB__" || val === "-") return [];
  if (!val.startsWith("-") && !val.includes("=")) return [val];
  const eq = val.indexOf("=");
  if (eq <= 0 || val.slice(0, eq).includes("?")) return [];
  const lhs = val.slice(0, eq);
  const rhs = val.slice(eq + 1);
  if (!rhs || path.isAbsolute(rhs) || rhs === "/dev/null" || rhs === "-" || rhs === "__METAFS_CMDSUB__") {
    return [];
  }
  if (!/^(?:--?[A-Za-z0-9][A-Za-z0-9_-]*|[A-Za-z_][A-Za-z0-9_]*)$/.test(lhs)) return [];
  const rhsFileUri = parseFileUriLocalPath(rhs);
  if (rhsFileUri) {
    return path.isAbsolute(rhsFileUri) || rhsFileUri === "/dev/null" ? [] : [rhsFileUri];
  }
  if (URL_SCHEME_RE.test(rhs)) return [];
  const forceByKey = KNOWN_PATH_EQ_LHS_RE.test(lhs);
  const pieces = rhs.includes(":") ? [rhs, ...rhs.split(":")] : [rhs];
  const out = [];
  for (const p of pieces) {
    if (!p || path.isAbsolute(p) || p === "/dev/null" || p === "-" || p === "__METAFS_CMDSUB__" || URL_SCHEME_RE.test(p)) continue;
    const pUri = parseFileUriLocalPath(p);
    if (pUri) {
      if (!path.isAbsolute(pUri) && pUri !== "/dev/null") out.push(pUri);
      continue;
    }
    if (forceByKey || p.includes("/") || (!p.includes("@") && OUT_CWD_REL_FILE_EXT_RE.test(p))) {
      out.push(p);
    }
  }
  return out;
}

function checkCandidateValue(val, maskedWord, activeCwds, roots, guardCfg, isWriteRedir, checkOutCwdRel = true, redirPrefix = "") {
  for (const decodedFileUri of extractAllFileUriLocalPaths(val)) {
    if (
      hasControlPlaneKeyword(decodedFileUri) &&
      (SLASH_QUALIFIED_CONTROL_PLANE_RE.test(decodedFileUri) || BARE_CONTROL_PLANE_RE.test(decodedFileUri))
    ) {
      return {
        reason: formatShellGuardDeny(`URI \`${fmtSnippet(val)}\` accesses MetaFS control-plane path`, roots, guardCfg),
        maskedWord,
      };
    }
  }
  const absHit = checkResolvedAbsCandidate(val, guardCfg, isWriteRedir);
  if (absHit) return { reason: formatShellGuardDeny(`path \`${fmtSnippet(absHit)}\` resolves outside allowed workspace`, roots, guardCfg), maskedWord };
  const dotHit = checkDotDotCandidates(val, activeCwds, guardCfg, isWriteRedir);
  if (dotHit) return { reason: formatShellGuardDeny(`relative traversal \`${fmtSnippet(dotHit)}\` escapes workspace \`work/\``, roots, guardCfg), maskedWord };
  if (checkOutCwdRel && activeCwds && activeCwds.length > 0) {
    const relCands = extractOutCwdRelCandidates(val, Boolean(redirPrefix) || isWriteRedir);
    if (relCands.length > 0) {
      for (const sc of activeCwds) {
        if (guardCfg.workOnlyMasks.length > 0 && guardCfg.workOnlyMasks.some((w) => isInside(sc, w))) continue;
        for (const relCand of relCands) {
          const candAbs = path.resolve(sc, relCand);
          if (checkSingleAbsPath(candAbs, guardCfg, isWriteRedir)) {
            const wsHint = guardCfg.wsLabel || "<ws>";
            if (redirPrefix) {
              const kind = isWriteRedir ? "write redirection" : "redirection";
              const safeVal = fmtSnippet(relCand, 64);
              const hostTarget = path.join(sc, safeVal);
              const workTarget = roots.workRoot ? path.join(roots.workRoot, safeVal) : safeVal;
              return {
                reason: `MetaFS guardrail: ${kind} \`${fmtSnippet(`${redirPrefix}${relCand}`)}\` in outer shell directory \`${sc}\` resolves to \`${hostTarget}\` outside workspace \`${roots.workRoot}\` — \`cd "${roots.workRoot}"\` first, redirect to \`"${workTarget}"\`, or run via \`metafs exec ${wsHint} --git-shim=readonly -- sh -c '...'\`.`,
                maskedWord,
              };
            }
            return {
              reason: `MetaFS guardrail: relative path \`${fmtSnippet(val)}\` in host directory \`${fmtSnippet(sc)}\` targets \`${fmtSnippet(candAbs)}\` outside workspace \`${roots.workRoot}\` — \`cd "${roots.workRoot}"\` first or run via \`metafs exec ${wsHint} --git-shim=readonly -- sh -c '...'\`.`,
              maskedWord,
            };
          }
        }
      }
    }
  }
  return { reason: null, maskedWord };
}

function extractCdTargetWord(seg, cmdIdx) {
  for (let i = cmdIdx + 1; i < seg.words.length; i += 1) {
    const w = seg.words[i];
    if (w.value === "--") return i + 1 < seg.words.length ? seg.words[i + 1] : null;
    if (w.value === "-L" || w.value === "-P" || w.value === "-e" || w.value === "-@") continue;
    return w;
  }
  return null;
}

function findForbiddenShellPathReason(rawCmd, roots, guardCfg, depth = 0, inheritedCwds = null, preLex = null) {
  if (typeof rawCmd !== "string" || !rawCmd) return null;
  if (depth > 4) return formatShellGuardDeny("nested shell command depth exceeded (fail-closed)", roots, guardCfg);

  const lex = preLex || lexShellCommand(rawCmd);
  if (!lex.ok) {
    if (lex.fatal) {
      return formatShellGuardDeny(`blocked NUL/invalid escape in shell command (${lex.error}: \`${fmtSnippet(rawCmd)}\`, fail-closed)`, roots, guardCfg);
    }
    const maskedRaw = maskAllowedDirs(rawCmd, guardCfg, { wholeToken: false });
    const hard = findHardForbiddenMatch(maskedRaw, guardCfg);
    if (hard) return formatShellGuardDeny(`unparseable command (${lex.error}) references protected path \`${fmtSnippet(hard)}\``, roots, guardCfg);
    if (BARE_CONTROL_PLANE_RE.test(maskedRaw) || /(?:^|[\s'"=:,;&|(<])\.\.(?:$|[\/\s'"&|;:,)>])/.test(maskedRaw)) {
      return formatShellGuardDeny(`unparseable command (${lex.error}) contains \`..\` or MetaFS control-plane token \`${fmtSnippet(rawCmd)}\``, roots, guardCfg);
    }
    return null;
  }

  let cwdSet = Array.isArray(inheritedCwds)
    ? [...inheritedCwds]
    : guardCfg.initialCwd && guardCfg.workOnlyMasks.length > 0
      ? [guardCfg.initialCwd]
      : [];
  let oldPwdSet = null;
  let dirStack = [];
  const groupStack = [];
  const varMap = new Map();

  for (let sIdx = 0; sIdx < lex.segments.length; sIdx += 1) {
    const seg = lex.segments[sIdx];
    for (const g of seg.groupOpens) {
      groupStack.push({
        cwdSet: [...cwdSet],
        oldPwdSet: oldPwdSet ? [...oldPwdSet] : null,
        dirStack: dirStack.map((d) => [...d]),
        varMap: new Map(varMap),
      });
    }
    recordSegmentAssignments(seg, varMap, roots);

    const tokens = seg.tokens;
    const cmdIdx = peelCommandWrappers(tokens);
    let metafsExecSepWordIdx = -1;
    let segCwds = cwdSet;

    const chdirHints = extractSegmentChdirHints(tokens, cmdIdx);
    if (chdirHints.length > 0 && cwdSet.length > 0) {
      let cur = cwdSet;
      for (const hint of chdirHints) {
        const next = [];
        for (const base of cur) {
          const walkRes = resolvePathComponentsReal(hint, base, guardCfg, false);
          if (!walkRes.ok || walkRes.escaped || isForbiddenExternalChdirTarget(walkRes.real, roots, guardCfg)) {
            return formatShellGuardDeny(`\`-C ${fmtSnippet(hint)}\` escapes workspace root`, roots, guardCfg);
          }
          next.push(walkRes.lex);
        }
        cur = [...new Set(next)];
      }
      segCwds = cur;
    }

    if (cmdIdx < tokens.length) {
      const shellScript = getShellCommandArg(tokens, cmdIdx);
      if (shellScript !== null) {
        const r = findForbiddenShellPathReason(shellScript, roots, guardCfg, depth + 1, segCwds);
        if (r) return r;
      }
      const unwrappedExec = unwrapMetafsExecSlice(tokens, seg.words);
      if (unwrappedExec.enteredExec) {
        metafsExecSepWordIdx = tokens.length - unwrappedExec.tokens.length - 1;
        const execCwds = roots.workRoot ? [roots.workRoot] : segCwds;
        const innerScript =
          unwrappedExec.cmdIdx < unwrappedExec.tokens.length
            ? getShellCommandArg(unwrappedExec.tokens, unwrappedExec.cmdIdx)
            : null;
        if (innerScript !== null) {
          const r = findForbiddenShellPathReason(innerScript, roots, guardCfg, depth + 1, execCwds);
          if (r) return r;
        }
      }
    }

    for (const sub of seg.substitutions) {
      const r = findForbiddenShellPathReason(sub, roots, guardCfg, depth + 1, cwdSet);
      if (r) return r;
    }

    const cmdBase = cmdIdx < tokens.length ? path.basename(tokens[cmdIdx]) : "";
    if (cmdBase === "git" && segCwds.length > 0) {
      const { subIdx, repoHints } = inspectGitInvocation(tokens, cmdIdx);
      if (subIdx >= 0 && tokens[subIdx] === "init") {
        const forbiddenForInit = [
          ...guardCfg.hostCandidates,
          ...guardCfg.workOnlyMasks,
          roots.hostMetafsRoot,
          roots.hostMetafsReal,
          roots.metafsHome,
          roots.metafsHomeReal,
        ].filter(Boolean);
        const externalInitDirs = [];
        const allSafeExternal = segCwds.every((sc) => {
          const { initDir, extraGitDirs, unknownExpansion } = extractGitInitTargets(tokens, seg.words, cmdIdx, subIdx, repoHints, sc, varMap);
          const dirs = [initDir, ...extraGitDirs].filter(Boolean);
          if (unknownExpansion || dirs.length === 0) return false;
          const bad = dirs.some((d) => {
            const dLex = path.resolve(d);
            const dReal = safeRealOrResolved(dLex);
            return forbiddenForInit.some((fr) => isInside(dLex, fr) || isInside(dReal, fr) || isInside(fr, dReal));
          });
          if (!bad && initDir) externalInitDirs.push(path.resolve(initDir));
          return !bad;
        });
        if (allSafeExternal && externalInitDirs.length > 0) {
          segCwds = [...new Set(externalInitDirs)];
        }
      }
    }
    if (guardCfg.preserveInitialCwd && cmdBase && HOST_CWD_BLOCKED_BINS.has(cmdBase)) {
      const hostCwdHit = segCwds.find(
        (sc) =>
          guardCfg.hostCandidates.some((h) => isInside(sc, h)) &&
          !guardCfg.workOnlyMasks.some((w) => isInside(sc, w))
      );
      if (hostCwdHit) {
        const wsHint = guardCfg.wsLabel || "<ws>";
        return `MetaFS guardrail: command \`${fmtSnippet(seg.raw)}\` runs \`${cmdBase}\` directly in host repository \`${hostCwdHit}\` instead of workspace \`${roots.workRoot}\` — \`cd "${roots.workRoot}"\` first or run \`metafs exec ${wsHint} --git-shim=readonly -- ${fmtSnippet(seg.raw, 60)}\`.`;
      }
    }

    const segAllInWork =
      guardCfg.workOnlyMasks.length > 0 &&
      segCwds.length > 0 &&
      segCwds.every((sc) => guardCfg.workOnlyMasks.some((w) => isInside(sc, w)));

    const { patternIndices, textIndices } = classifyBenignTextWordIndices(seg, lex.segments, sIdx, roots);
    for (let wIdx = 0; wIdx < seg.words.length; wIdx += 1) {
      const w = seg.words[wIdx];
      const postExecSep = metafsExecSepWordIdx >= 0 && wIdx > metafsExecSepWordIdx;
      const activeWordCwds = postExecSep && roots.workRoot ? [roots.workRoot] : segCwds;
      const wordAllInWork = postExecSep ? Boolean(roots.workRoot) : segAllInWork;
      const isPatternWord = patternIndices.has(wIdx);
      const isTextWord = textIndices.has(wIdx);
      const isExemptWord = isPatternWord || isTextWord;

      if (
        wordAllInWork &&
        !w.hasExpansion &&
        !w.hasUnquotedBrace &&
        !w.hasUnquotedGlob &&
        !mayNeedTokenPathScan(w.value)
      ) {
        continue;
      }

      const exp = expandWordVariants(w, varMap, roots, oldPwdSet);
      if (exp.denyLabel) {
        return formatShellGuardDeny(`unsafe expansion \`${fmtSnippet(exp.denyLabel)}\` (locale quote or unknown OLDPWD/brace traversal)`, roots, guardCfg);
      }
      const isSafeExempt = isExemptWord && isSafeBenignWord(w, { allowUnquoted: true });
      const checkOutCwdRel =
        !wordAllInWork &&
        (wIdx < cmdIdx
          ? w.value.includes("=") && cmdBase !== "metafs"
          : wIdx === cmdIdx
            ? w.value.includes("/")
            : cmdBase !== "metafs" && !isExemptWord);

      for (const variant of exp.variants) {
        if (wordAllInWork && !mayNeedTokenPathScan(variant)) continue;
        let effectiveVariant = variant;
        if (
          !wordAllInWork &&
          (cmdBase === "cd" || cmdBase === "pushd") &&
          wIdx > cmdIdx &&
          !path.isAbsolute(variant) &&
          activeWordCwds.length === 1
        ) {
          const resolvedCd = path.resolve(activeWordCwds[0], variant);
          if (guardCfg.workOnlyMasks.some((wm) => isInside(resolvedCd, wm))) {
            effectiveVariant = resolvedCd;
          }
        }
        const maskedWord = maskAllowedDirs(effectiveVariant, guardCfg, { wholeToken: true });
        const hard = findHardForbiddenMatch(maskedWord, guardCfg, isSafeExempt);
        if (hard) return formatShellGuardDeny(`token \`${fmtSnippet(w.raw || variant)}\` references protected path \`${fmtSnippet(hard)}\``, roots, guardCfg);
        if (!isSafeExempt) {
          const chk = checkCandidateValue(effectiveVariant, maskedWord, activeWordCwds, roots, guardCfg, false, checkOutCwdRel);
          if (chk.reason) return chk.reason;
          if (hasControlPlaneKeyword(maskedWord) && BARE_CONTROL_PLANE_RE.test(maskedWord)) {
            return formatShellGuardDeny(`token \`${fmtSnippet(w.raw || variant)}\` accesses MetaFS control-plane artifact directly`, roots, guardCfg);
          }
        }
      }
    }

    for (const redir of seg.redirs) {
      if (typeof redir.heredocBody === "string") {
        const hdScripts = extractShellHeredocScripts(seg, tokens, cmdIdx);
        if (hdScripts.length > 0) {
          const hdCwds = metafsExecSepWordIdx >= 0 && roots.workRoot ? [roots.workRoot] : segCwds;
          const r = findForbiddenShellPathReason(redir.heredocBody, roots, guardCfg, depth + 1, hdCwds);
          if (r) return r;
        } else if (isBenignDataHeredocSink(cmdBase, seg, lex.segments, sIdx, roots)) {
          if (!redir.heredocQuoted && redir.heredocHasExpansion && /\$METAFS_HOME\b|\$\{METAFS_HOME\}/.test(redir.heredocBody)) {
            return formatShellGuardDeny("heredoc body references protected path `$METAFS_HOME`", roots, guardCfg);
          }
        } else {
          const maskedBody = maskAllowedDirs(redir.heredocBody, guardCfg, { wholeToken: false });
          const hard = findHardForbiddenMatch(maskedBody, guardCfg);
          if (hard) return formatShellGuardDeny(`heredoc body references protected path \`${fmtSnippet(hard)}\``, roots, guardCfg);
          if (BARE_CONTROL_PLANE_RE.test(maskedBody)) {
            return formatShellGuardDeny(`\`${cmdBase || "command"}\` heredoc references MetaFS control-plane artifact`, roots, guardCfg);
          }
          const dotHit = checkDotDotCandidates(redir.heredocBody, segCwds, guardCfg, false);
          if (dotHit) return formatShellGuardDeny(`\`${cmdBase || "command"}\` heredoc path \`${fmtSnippet(dotHit)}\` escapes workspace \`work/\``, roots, guardCfg);
        }
        continue;
      }
      if (!redir.target || redir.isFdDup) continue;
      const redirFrame =
        redir.afterCloses > 0 && groupStack.length >= redir.afterCloses
          ? groupStack[groupStack.length - redir.afterCloses]
          : null;
      const redirCwds = redirFrame ? redirFrame.cwdSet : cwdSet;
      const redirOldPwds = redirFrame ? redirFrame.oldPwdSet : oldPwdSet;
      const redirVars = redirFrame ? redirFrame.varMap : varMap;
      if (redir.target.hasCmdSubst && redirCwds !== cwdSet) {
        const subLex = lexShellCommand(redir.target.raw);
        if (subLex.ok) {
          for (const sub of subLex.substitutions) {
            const r = findForbiddenShellPathReason(sub, roots, guardCfg, depth + 1, redirCwds);
            if (r) return r;
          }
        }
      }
      const isHereString = redir.op === "<<<";
      const isWriteRedir = !isHereString && redir.op.includes(">");
      const redirPrefix = isHereString ? "" : `${redir.fd && redir.fd !== "&" ? redir.fd : ""}${redir.op}`;
      const exp = expandWordVariants(redir.target, redirVars, roots, redirOldPwds);
      if (exp.denyLabel) {
        return formatShellGuardDeny(`redirection \`${redir.op} ${fmtSnippet(exp.denyLabel)}\` uses unsafe expansion`, roots, guardCfg);
      }
      for (const tv of exp.variants) {
        if (isHereString && SHELL_BIN_NAMES.has(cmdBase) && getShellCommandArg(tokens, cmdIdx) === null) {
          const r = findForbiddenShellPathReason(tv, roots, guardCfg, depth + 1, segCwds);
          if (r) return r;
        }
        if (isWriteRedir && path.isAbsolute(tv) && guardCfg.runtimeOnlyRoots.some((rt) => isInside(path.resolve(tv), rt))) {
          return formatShellGuardDeny(`write redirection \`${redir.op} ${fmtSnippet(tv)}\` targets read-only runtime bindings directory`, roots, guardCfg);
        }
        const isExemptHereString =
          isHereString &&
          isBenignDataHeredocSink(cmdBase, seg, lex.segments, sIdx, roots) &&
          !redir.target.hasVarExpansion &&
          !redir.target.hasLocaleQuote;
        const maskedTv = maskAllowedDirs(tv, guardCfg, { wholeToken: !isHereString });
        const hardTv = findHardForbiddenMatch(maskedTv, guardCfg, isExemptHereString);
        if (hardTv) {
          return formatShellGuardDeny(`redirection \`${redir.op} ${fmtSnippet(tv)}\` references protected path \`${fmtSnippet(hardTv)}\``, roots, guardCfg);
        }
        const chk = checkCandidateValue(tv, maskedTv, redirCwds, roots, guardCfg, isWriteRedir, !isHereString, redirPrefix);
        if (chk.reason) return chk.reason;
        if (!isHereString && hasControlPlaneKeyword(maskedTv) && BARE_CONTROL_PLANE_RE.test(maskedTv)) {
          return formatShellGuardDeny(`redirection \`${redir.op} ${fmtSnippet(tv)}\` targets MetaFS control-plane artifact`, roots, guardCfg);
        }
      }
    }

    if (guardCfg.workOnlyMasks.length > 0 && cmdIdx < tokens.length) {
      const verb = tokens[cmdIdx];
      const inPipe = seg.opAfter === "|" || seg.opAfter === "|&";
      if (verb === "popd" && !inPipe) {
        if (dirStack.length === 0) return formatShellGuardDeny("`popd` on empty directory stack leaves workspace `work/`", roots, guardCfg);
        oldPwdSet = cwdSet;
        cwdSet = dirStack.pop();
      } else if (verb === "cd" || verb === "pushd") {
        const isPushd = verb === "pushd";
        const cdWord = extractCdTargetWord(seg, cmdIdx);
        if (!cdWord) {
          if (!isPushd || dirStack.length === 0) {
            return formatShellGuardDeny(`bare \`${verb}\` jumps to \`$HOME\` outside workspace \`work/\``, roots, guardCfg);
          }
          if (!inPipe) {
            const top = dirStack.pop();
            dirStack.push([...cwdSet]);
            oldPwdSet = cwdSet;
            cwdSet = top;
          }
        } else if (cdWord.value === "-") {
          if (!oldPwdSet || oldPwdSet.length === 0) {
            return formatShellGuardDeny(`\`${verb} -\` jumps to unknown external \`$OLDPWD\` outside workspace \`work/\``, roots, guardCfg);
          }
          if (!inPipe) {
            if (isPushd) dirStack.push([...cwdSet]);
            const prev = oldPwdSet;
            oldPwdSet = cwdSet;
            cwdSet = seg.opAfter === "&&" ? prev : [...new Set([...cwdSet, ...prev])];
          }
        } else {
          const exp = expandWordVariants(cdWord, varMap, roots, oldPwdSet);
          if (exp.denyLabel) return formatShellGuardDeny(`\`${verb} ${fmtSnippet(exp.denyLabel)}\` escapes workspace \`work/\``, roots, guardCfg);
          if (exp.variants.some((v) => /[$`*?[\]]/.test(v))) {
            if (!inPipe) cwdSet = [];
          } else if (cwdSet.length > 0) {
            const nextCwds = [];
            for (const variant of exp.variants) {
              for (const c of cwdSet) {
                const walkRes = resolvePathComponentsReal(variant, c, guardCfg, false);
                if (!walkRes.ok || walkRes.escaped || isForbiddenExternalChdirTarget(walkRes.real, roots, guardCfg)) {
                  return formatShellGuardDeny(`\`${verb} ${fmtSnippet(cdWord.raw || variant)}\` leaves workspace \`work/\``, roots, guardCfg);
                }
                nextCwds.push(walkRes.lex);
              }
            }
            if (!inPipe) {
              if (isPushd) dirStack.push([...cwdSet]);
              oldPwdSet = cwdSet;
              const allDirs =
                (seg.opAfter === ";" || seg.opAfter === "\n") &&
                nextCwds.every((nc) => {
                  try {
                    return fs.statSync(nc).isDirectory();
                  } catch {
                    return false;
                  }
                });
              cwdSet = seg.opAfter === "&&" || allDirs ? [...new Set(nextCwds)] : [...new Set([...cwdSet, ...nextCwds])];
            }
          }
        }
      }
    }

    for (const g of seg.groupCloses) {
      if (groupStack.length > 0) {
        const snap = groupStack.pop();
        if (g === "(") {
          cwdSet = snap.cwdSet;
          oldPwdSet = snap.oldPwdSet;
          dirStack = snap.dirStack;
          varMap.clear();
          for (const [k, v] of snap.varMap) varMap.set(k, v);
        }
      }
    }
  }
  return null;
}

function findJailedShellPathDenyReason(rawCmd, jail, roots, preLex = null) {
  return withRealPathCache(() => findForbiddenShellPathReason(rawCmd, roots, buildShellGuardConfig(roots, { wsLabel: jail.ws }), 0, null, preLex));
}

export function findForbiddenWorkspaceShellPathReason(
  rawCmd,
  { hostRoot, workRoot = "", initialCwd = "", node = "", extraHostRoots = [], extraWorkRoots = [], extraRuntimeRoots = [], preLex = null } = {}
) {
  if (typeof rawCmd !== "string" || !rawCmd || !hostRoot) return null;
  return withRealPathCache(() => {
    const effectiveWork = workRoot || path.join(hostRoot, ".metafs", "nodes", node || "__unknown__", "work");
    const roots = computeJailRoots({ ws: "workspace", node, shim: "readonly", host: hostRoot, work: effectiveWork });
    const guardCfg = buildShellGuardConfig(roots, {
      initialCwd,
      preserveInitialCwd: Boolean(initialCwd && (workRoot || node)),
      extraHostRoots,
      extraWorkRoots,
      extraRuntimeRoots,
      wsLabel: node,
    });
    if (!workRoot && !node) {
      guardCfg.allowMasks = guardCfg.allowMasks.filter((p) => !p.includes("__unknown__"));
      guardCfg.workOnlyMasks = guardCfg.workOnlyMasks.filter((p) => !p.includes("__unknown__"));
      guardCfg.allowMaskEntries = guardCfg.allowMasks.map(compileAllowMaskEntry);
      guardCfg.initialCwd = "";
      guardCfg.preserveInitialCwd = false;
    }
    return findForbiddenShellPathReason(rawCmd, roots, guardCfg, 0, null, preLex);
  });
}

export function containsForbiddenWorkspaceShellPath(rawCmd, opts = {}) {
  return Boolean(findForbiddenWorkspaceShellPathReason(rawCmd, opts));
}

const WRAPPER_SPECS = {
  env: {
    bool: wordSet("-i -0 -v --ignore-environment --null --debug"),
    val: wordSet("-u -C -S --unset --chdir --split-string"),
    valPrefixes: ["--unset=", "--chdir=", "--split-string=", "-C", "-S", "-u"],
    allowAssign: true,
  },
  command: { bool: wordSet("-p -v -V") },
  exec: { bool: wordSet("-c -l"), val: wordSet("-a") },
  nohup: {},
  time: { bool: wordSet("-p") },
  nice: { val: wordSet("-n"), reBool: /^-[0-9]+$/ },
  timeout: {
    bool: wordSet("--preserve-status --foreground --verbose"),
    val: wordSet("-k -s --kill-after --signal"),
    valPrefixes: ["--kill-after=", "--signal="],
    positionalArgs: 1,
  },
  stdbuf: { val: wordSet("-i -o -e"), reBool: /^-[ioe].+/ },
  ionice: { bool: wordSet("-t"), val: wordSet("-c -n"), valPrefixes: ["-c", "-n"] },
  caffeinate: { val: wordSet("-t -w"), reBool: /^-[dimsu]+$/ },
  builtin: {},
};

function peelCommandWrappers(tokens) {
  let idx = 0;
  while (idx < tokens.length) {
    const tok = tokens[idx];
    if (SHELL_CONTROL_KEYWORDS.has(tok) || /^[A-Za-z_][A-Za-z0-9_]*=/.test(tok)) {
      idx += 1;
      continue;
    }
    const base = path.basename(tok);
    const spec = (tok === "exec" || tok === "builtin") ? WRAPPER_SPECS[tok] : (tok !== "exec" && tok !== "builtin" ? WRAPPER_SPECS[base] : null);
    if (!spec) break;
    idx += 1;
    while (idx < tokens.length) {
      const t = tokens[idx];
      if (t === "--") {
        idx += 1;
        break;
      }
      if (spec.allowAssign && /^[A-Za-z_][A-Za-z0-9_]*=/.test(t)) idx += 1;
      else if (spec.bool?.has(t) || (spec.reBool && spec.reBool.test(t))) idx += 1;
      else if (spec.val?.has(t)) idx += 2;
      else if (spec.valPrefixes?.some((p) => t.startsWith(p) && t.length > p.length)) idx += 1;
      else break;
    }
    if (spec.positionalArgs && idx < tokens.length) idx += spec.positionalArgs;
  }
  return idx;
}

function getShellCommandArg(tokens, startIdx) {
  const cmd = tokens[startIdx];
  if (!cmd || !SHELL_BIN_NAMES.has(path.basename(cmd))) return null;
  for (let i = startIdx + 1; i < tokens.length; i += 1) {
    const t = tokens[i];
    if (t === "--") return null;
    if (t === "-o" || t === "+o") i += 1;
    else if (/^-[A-Za-z]*c[A-Za-z]*$/.test(t)) return i + 1 < tokens.length ? tokens[i + 1] : null;
    else if (!t.startsWith("-") && !t.startsWith("+")) return null;
  }
  return null;
}

function parseWsSubcmdArgs(subcmd, args, wsName) {
  const [valueFlags, boolFlags] =
    subcmd === "exec"
      ? [METAFS_EXEC_VALUE_FLAGS, METAFS_EXEC_BOOL_FLAGS]
      : subcmd === "env"
        ? [METAFS_ENV_VALUE_FLAGS, METAFS_ENV_BOOL_FLAGS]
        : subcmd === "snap"
          ? [METAFS_SNAP_VALUE_FLAGS, METAFS_SNAP_BOOL_FLAGS]
          : [new Set(), METAFS_STATUS_BOOL_FLAGS];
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
        const val = eq >= 0 ? tok.slice(eq + 1) : args[++i];
        if (flag === "--git-shim") gitShim = val ?? "";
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
  if (!tokens || tokens.length === 0) return null;
  if (depth > 3) return { deny: `MetaFS jail: nested command depth exceeded on \`${fmtSnippet(tokens.join(" "))}\` (fail-closed) — invoke \`metafs exec ${jail.ws} -- <cmd>\` directly.` };
  const idx = peelCommandWrappers(tokens);
  if (idx >= tokens.length) return null;

  const cmd = tokens[idx];
  const base = path.basename(cmd);
  if (cmd === "eval") {
    const joined = tokens.slice(idx + 1).join(" ");
    if (/(?:^|\s|\/)metafs(?:\s|$)/.test(joined)) {
      return { deny: `MetaFS jail: blocked \`eval\` invoking \`metafs\` (\`${fmtSnippet(tokens.slice(idx).join(" "))}\`) — run \`metafs status|snap|exec ${jail.ws}\` directly without \`eval\`.` };
    }
  }

  const shellScript = getShellCommandArg(tokens, idx);
  if (shellScript !== null) return checkChainedMetafs(shellScript, jail, depth + 1);
  if (cmd !== "metafs" && base !== "metafs") return null;

  let subIdx = idx + 1;
  while (subIdx < tokens.length && (tokens[subIdx] === "--json" || tokens[subIdx] === "--dry-run")) subIdx += 1;
  if (subIdx >= tokens.length) {
    return { deny: `MetaFS jail: blocked bare \`metafs\` invocation — run \`metafs status ${jail.ws} --json\` or \`metafs snap ${jail.ws} -m "<msg>" --json\`.` };
  }

  const subcmd = tokens[subIdx];
  if (ALLOWED_METAFS_INFO_FLAGS.has(subcmd) || ALLOWED_METAFS_GLOBAL_SUBCMDS.has(subcmd)) return { allow: true };
  if (FORBIDDEN_METAFS_SUBCMDS.has(subcmd)) {
    return {
      deny: `MetaFS jail: blocked \`metafs ${subcmd}\` (\`${fmtSnippet(tokens.slice(idx).join(" "))}\`) inside jailed workspace \`${jail.ws}\` — workers may only run \`metafs status|snap|exec|env ${jail.ws}\` or read-only \`metafs ls|show|diff|refs|leases|ops\` (leave \`export\`/\`rm\`/\`restore\` to the coordinator).`,
    };
  }
  if (ALLOWED_METAFS_WS_SUBCMDS.has(subcmd)) {
    const subArgs = tokens.slice(subIdx + 1);
    const parsed = parseWsSubcmdArgs(subcmd, subArgs, jail.ws);
    if (parsed.error) return { deny: parsed.error };
    if (parsed.targetWs !== jail.ws) {
      return {
        deny: `MetaFS jail: \`metafs ${subcmd}\` targeted \`${parsed.targetWs || "<missing>"}\`, but this worker is restricted to \`${jail.ws}\` — run \`metafs ${subcmd} ${jail.ws} ...\` instead.`,
      };
    }
    if ((subcmd === "exec" || subcmd === "env") && jail.shim === "readonly" && parsed.gitShim === "off") {
      return {
        deny: `MetaFS jail: blocked \`--git-shim=off\` downgrade on \`metafs ${subcmd} ${jail.ws}\` — use \`--git-shim=readonly\` and save checkpoints via \`metafs snap ${jail.ws} -m "<msg>" --json\`.`,
      };
    }
    if (subcmd === "exec") {
      if (parsed.sepIdx < 0 || parsed.sepIdx + 1 >= subArgs.length) {
        return { deny: `MetaFS jail: \`metafs exec ${jail.ws}\` is missing \`-- <cmd...>\` — run \`metafs exec ${jail.ws} --git-shim=${jail.shim} -- <cmd...>\`.` };
      }
      const innerTokens = subArgs.slice(parsed.sepIdx + 1);
      const wtMatch = matchGitWorktreeAddInTokens(innerTokens, depth + 1);
      if (wtMatch) return { deny: formatWorktreeDenyReason(wtMatch) };
      const innerCheck = inspectTokens(innerTokens, jail, depth + 1);
      if (innerCheck?.deny) return innerCheck;
      return { allow: true, isExec: true };
    }
    return { allow: true };
  }
  return {
    deny: `MetaFS jail: unknown or disallowed subcommand \`metafs ${subcmd}\` — allowed worker commands are \`metafs status|snap|exec|env ${jail.ws}\` and \`metafs ls|show|diff|refs|leases|ops\`.`,
  };
}

const LIGHTWEIGHT_READONLY_CMDS = wordSet(
  "rg grep egrep fgrep ls ll la cat head tail wc stat file diff cmp pwd printenv which type dirname basename realpath readlink tree tr cut sort uniq nl fd echo printf true false"
);
const FIND_MUTATING_FLAGS = wordSet("-exec -execdir -ok -okdir -delete -fprint -fprint0 -fprintf -fls");

function isLightweightReadonlyLex(lex, jail) {
  if (!lex.ok || lex.segments.length === 0 || lex.substitutions.length > 0) return false;
  for (const seg of lex.segments) {
    if (seg.redirs.length > 0 || seg.subshellOpens > 0 || seg.subshellCloses > 0 || seg.opAfter === "&") return false;
    const tokens = seg.tokens;
    if (tokens.length === 0) return false;
    const idx = peelCommandWrappers(tokens);
    if (hasUnsafeWrapperOption(tokens, idx)) return false;
    if (idx >= tokens.length) {
      if (path.basename(tokens[tokens.length - 1]) === "env") continue;
      return false;
    }
    if (getShellCommandArg(tokens, idx) !== null) return false;
    const base = path.basename(tokens[idx]);
    const cmdArgs = tokens.slice(idx + 1);
    if (LIGHTWEIGHT_READONLY_CMDS.has(base)) continue;
    if (base === "env" && cmdArgs.length === 0) continue;
    if (base === "git" && jail.shim === "readonly") continue;
    if (base === "find" && !cmdArgs.some((t) => FIND_MUTATING_FLAGS.has(t))) continue;
    if (base === "sed") {
      let hasQuiet = false;
      let hasInPlace = false;
      for (const tok of cmdArgs) {
        if (tok === "--") break;
        if (tok === "-n" || tok === "--quiet" || tok === "--silent" || /^-[A-Za-z]*n[A-Za-z]*$/.test(tok)) hasQuiet = true;
        if (tok === "-i" || tok.startsWith("-i") || tok === "--in-place" || tok.startsWith("--in-place=") || /^-[A-Za-z]*i/.test(tok)) {
          hasInPlace = true;
          break;
        }
      }
      if (hasQuiet && !hasInPlace) continue;
    }
    return false;
  }
  return true;
}

function isPureQuotedCatHeredocSubst(subCmd) {
  const subLex = lexShellCommand(subCmd);
  if (!subLex.ok || subLex.segments.length !== 1 || subLex.substitutions.length > 0) return false;
  const s = subLex.segments[0];
  if (s.tokens.length !== 1 || s.tokens[0] !== "cat") return false;
  return s.redirs.length === 1 && typeof s.redirs[0].heredocBody === "string" && s.redirs[0].heredocQuoted === true;
}

function checkChainedMetafs(rawCmd, jail, depth = 0, preLex = null) {
  if (depth > 3) return { deny: `MetaFS jail: nested command depth exceeded on \`${fmtSnippet(rawCmd)}\` (fail-closed) — invoke \`metafs exec ${jail.ws} -- <cmd>\` directly.` };
  const lex = preLex || lexShellCommand(rawCmd);
  if (!lex.ok) {
    if (/(?:^|\s|\/|['"(])metafs(?:\s|$|['")])/.test(rawCmd)) {
      return { deny: `MetaFS jail: could not parse \`metafs\` shell command (${lex.error}: \`${fmtSnippet(rawCmd)}\`) — fix quoting and invoke \`metafs status|snap|exec ${jail.ws}\` cleanly.` };
    }
    return null;
  }
  let hasExec = false;
  for (const seg of lex.segments) {
    for (const sub of seg.substitutions) {
      const subCheck = checkChainedMetafs(sub, jail, depth + 1);
      if (subCheck?.deny) return subCheck;
      if (subCheck?.isExec) hasExec = true;
    }
    const tokens = seg.tokens;
    const cmdIdx = peelCommandWrappers(tokens);
    for (const hdScript of extractShellHeredocScripts(seg, tokens, cmdIdx)) {
      const hdCheck = checkChainedMetafs(hdScript, jail, depth + 1);
      if (hdCheck?.deny) return hdCheck;
      if (hdCheck?.isExec) hasExec = true;
    }
    const check = inspectTokens(tokens, jail, depth);
    if (check?.deny) return check;
    if (check?.isExec) hasExec = true;
  }
  return hasExec ? { isExec: true } : null;
}

export function evaluateJailToolCall(toolName, args, jail, callerCwd = "") {
  return withRealPathCache(() => evaluateJailToolCallUncached(toolName, args, jail, callerCwd));
}

function evaluateJailToolCallUncached(toolName, args, jail, callerCwd = "") {
  if (!jail || jail.invalid === true) {
    return { decision: "deny", reason: jail?.reason || "MetaFS jail: invalid jail state (fail-closed) — ask the coordinator to re-provision the workspace." };
  }
  if (jail.missingWork === true) {
    return {
      decision: "deny",
      reason: `MetaFS jail: workspace \`${jail.ws || "unknown"}\` work_path \`${jail.work || ""}\` no longer exists (fail-closed) — stop editing and notify the coordinator.`,
    };
  }

  const name = String(toolName || "");
  const a = args && typeof args === "object" && !Array.isArray(args) ? args : {};
  const roots = computeJailRoots(jail);

  if (/swarm/i.test(name) || /subagent/i.test(name) || name === "run_workflow" || /metafs/i.test(name)) {
    return {
      decision: "deny",
      reason: `MetaFS jail: blocked orchestration/control-plane tool \`${name}\` inside jailed workspace \`${jail.ws}\` — work directly inside \`${roots.workRoot}/\`, run CLI checks via \`run_command\`, and snapshot with \`metafs snap ${jail.ws} -m "<msg>" --json\`.`,
    };
  }
  if (name === "call_mcp_tool") {
    const serverName = a.ServerName;
    if (typeof serverName !== "string" || !serverName || /metafs|agy-fast/i.test(serverName)) {
      return {
        decision: "deny",
        reason: `MetaFS jail: blocked \`call_mcp_tool\` targeting server \`${typeof serverName === "string" ? serverName : "<missing>"}\` (tool \`${typeof a.ToolName === "string" ? a.ToolName : "unknown"}\`) — use built-in file tools on \`${roots.workRoot}/\` and \`run_command\` instead.`,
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
          return { decision: "deny", reason: `MetaFS jail: empty or non-string \`${key}\` on \`${name}\` (fail-closed) — pass an absolute path under \`${roots.workRoot}/\`.` };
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
    if (!writeMode) {
      for (const arrKey of FILE_PATH_ARRAY_KEYS) {
        if (!(arrKey in a) || a[arrKey] === undefined) continue;
        if (!Array.isArray(a[arrKey])) {
          return { decision: "deny", reason: `MetaFS jail: \`${arrKey}\` on \`${name}\` must be an array of paths under \`${roots.workRoot}/\` (fail-closed).` };
        }
        const cloned = [...a[arrKey]];
        let arrChanged = false;
        for (let i = 0; i < cloned.length; i += 1) {
          if (typeof cloned[i] !== "string" || cloned[i].length === 0) {
            return { decision: "deny", reason: `MetaFS jail: malformed entry at \`${arrKey}[${i}]\` on \`${name}\` — pass valid string paths under \`${roots.workRoot}/\`.` };
          }
          const res = evaluatePath(cloned[i], jail, roots, { writeMode: false, baseDir: roots.hostRoot });
          if (res.deny) return { decision: "deny", reason: res.deny };
          if (res.remapped) {
            cloned[i] = res.remapped;
            arrChanged = true;
          }
        }
        if (arrChanged) {
          overwrite[arrKey] = cloned;
          changed = true;
        }
      }
    }
    if (writeMode && !sawPathKey) {
      return { decision: "deny", reason: `MetaFS jail: missing target file path on \`${name}\` (fail-closed) — pass \`Path\` under \`${roots.workRoot}/\`.` };
    }
    return changed ? { decision: "allow", overwrite } : { decision: "allow" };
  }

  if (/agy-fast/i.test(name)) {
    if (/run_checks/i.test(name)) {
      return {
        decision: "deny",
        reason: `MetaFS jail: blocked \`${name}\` inside jailed workspace \`${jail.ws}\` — run builds and tests via \`run_command\` (auto-wrapped in \`metafs exec ${jail.ws}\`) instead.`,
      };
    }
    const isApplyEdits = /apply_edits/i.test(name);
    if (isApplyEdits) {
      if (a.verify !== undefined && a.verify !== null && String(a.verify).trim() !== "") {
        return {
          decision: "deny",
          reason: `MetaFS jail: blocked inline \`verify\` shell command (\`${fmtSnippet(a.verify)}\`) on \`${name}\` — omit \`verify\` and run verification via \`run_command\`.`,
        };
      }
      if (!Array.isArray(a.edits)) {
        return { decision: "deny", reason: `MetaFS jail: \`${name}\` requires an array \`edits\` parameter targeting \`${roots.workRoot}/\` (fail-closed).` };
      }
    }
    for (const arrKey of ["paths", "outlines", "lineRanges", "edits", "queries", "slices"]) {
      if (a[arrKey] !== undefined && !Array.isArray(a[arrKey])) {
        return { decision: "deny", reason: `MetaFS jail: \`${arrKey}\` on \`${name}\` must be an array (fail-closed).` };
      }
    }
    if (a.cwd !== undefined && typeof a.cwd !== "string") {
      return { decision: "deny", reason: `MetaFS jail: non-string \`cwd\` on \`${name}\` — pass \`cwd: "${roots.workRoot}"\`.` };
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
          return { decision: "deny", reason: `MetaFS jail: non-string entry at \`${listKey}[${i}]\` on \`${name}\` (fail-closed).` };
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
          return { decision: "deny", reason: `MetaFS jail: non-string entry at \`lineRanges[${i}]\` on \`${name}\` (fail-closed).` };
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
          return { decision: "deny", reason: `MetaFS jail: malformed entry in \`edits\` on \`${name}\` — each edit needs \`path\` inside \`${roots.workRoot}/\`.` };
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
            return {
              decision: "deny",
              reason: `MetaFS jail: blocked \`git\` repo-override flag in query \`${fmtSnippet(item.pattern)}\` — omit \`-C\`/\`--git-dir\`/\`--work-tree\` and run git queries via \`run_command\`.`,
            };
          }
          const pathDeny = findJailedShellPathDenyReason(item.pattern, jail, roots);
          if (pathDeny) return { decision: "deny", reason: pathDeny };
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
          return { decision: "deny", reason: `MetaFS jail: non-string \`${k}\` on \`${name}\` (fail-closed) — pass a shell command string.` };
        }
        cmdKey = k;
        foundKey = true;
        break;
      }
    }
    const rawCmd = foundKey ? a[cmdKey] : "";
    if (!rawCmd.trim()) return { decision: "allow" };
    const lex = lexShellCommand(rawCmd);
    const worktreeIntercept = detectWorktreeIntercept("run_command", { CommandLine: rawCmd }, "", lex);
    if (worktreeIntercept) return { decision: "deny", reason: worktreeIntercept.reason };

    const gitInitMatch = findGitInitMatch(rawCmd, {
      baseDir: roots.workRoot,
      workDir: roots.workRoot,
      forbiddenRoots: [
        roots.workRoot,
        roots.workReal,
        roots.hostRoot,
        roots.hostReal,
        roots.hostMetafsRoot,
        roots.hostMetafsReal,
        roots.metafsHome,
        roots.metafsHomeReal,
        roots.nodesDirReal,
      ],
      preLex: lex,
    });
    if (gitInitMatch) return { decision: "deny", reason: formatGitInitDenyReason(gitInitMatch, jail.ws) };

    const pathDeny = findJailedShellPathDenyReason(rawCmd, jail, roots, lex);
    if (pathDeny) return { decision: "deny", reason: pathDeny };

    const callerReal = typeof callerCwd === "string" && callerCwd.trim() ? safeRealOrResolved(callerCwd.trim()) : "";
    const needsHostCd = Boolean(callerReal && callerReal !== roots.hostReal && callerReal !== roots.workReal);
    const cdPrefix = needsHostCd ? `cd ${shellSingleQuote(roots.hostReal)} && ` : "";

    const chainedCheck = checkChainedMetafs(rawCmd, jail, 0, lex);
    if (chainedCheck?.deny) return { decision: "deny", reason: chainedCheck.deny };

    if (
      lex.ok &&
      lex.segments.length > 0 &&
      (lex.substitutions.length === 0 || lex.substitutions.every(isPureQuotedCatHeredocSubst))
    ) {
      const segChecks = lex.segments.map((seg) => inspectTokens(seg.tokens, jail, 0));
      if (segChecks.some((c) => c?.allow === true)) {
        let allDirectSafe = true;
        let inMetafsPipeline = false;
        for (let sIdx = 0; sIdx < lex.segments.length; sIdx += 1) {
          const seg = lex.segments[sIdx];
          const check = segChecks[sIdx];
          if (seg.opAfter === "&") {
            allDirectSafe = false;
            break;
          }
          if (check?.allow === true) {
            if (!hasOnlySafePassthroughRedirs(seg, roots)) {
              allDirectSafe = false;
              break;
            }
            inMetafsPipeline = seg.opAfter === "|" || seg.opAfter === "|&";
          } else if ((seg.opBefore === "|" || seg.opBefore === "|&") && inMetafsPipeline && isSafeStdinPipeFilter(seg, roots)) {
            inMetafsPipeline = seg.opAfter === "|" || seg.opAfter === "|&";
          } else {
            allDirectSafe = false;
            break;
          }
        }
        if (allDirectSafe) {
          if (!needsHostCd) return { decision: "allow" };
          const hasLooseControlOp = lex.segments.some((s) => s.opBefore === ";" || s.opBefore === ";;" || s.opBefore === "||" || s.opBefore === "\n");
          const rewritten = hasLooseControlOp ? `cd ${shellSingleQuote(roots.hostReal)} && {\n${rawCmd}\n}` : `${cdPrefix}${rawCmd}`;
          return { decision: "allow", overwrite: { [cmdKey]: rewritten } };
        }
      }
    }

    const noSlotFlag = Boolean(chainedCheck?.isExec) || isLightweightReadonlyLex(lex, jail) ? " --no-slot" : "";
    return {
      decision: "allow",
      overwrite: { [cmdKey]: `${cdPrefix}metafs exec ${jail.ws}${noSlotFlag} --git-shim=${jail.shim} -- sh -c ${shellSingleQuote(rawCmd)}` },
    };
  }

  return { decision: "allow" };
}
