import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import {
  buildSessionContext,
  buildSubagentContext,
  buildWorkerBrief,
  computeCommandId,
  computeScopedCommandId,
  containsForbiddenWorkspaceShellPath,
  detectWorktreeIntercept,
  evaluateJailToolCall,
  evaluatePreToolUse,
  resolveMetafsBin,
  sanitizeCommandPreview,
} from "./metafs-lib.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_DIR = path.resolve(__dirname, "..");
const REPO_ROOT = path.resolve(PLUGIN_DIR, "..", "..");
const ORIG_ENV = { ...process.env };
const ALLOWED_PLUGIN_KEYS = new Set([
  "name", "displayName", "version", "description", "logo",
  "author", "homepage", "repository", "suggestedPrompts", "disabled",
]);

let subprocessSpawns = 0;
const runSubprocess = (bin, args, opts = {}) => (subprocessSpawns += 1, execFileSync(bin, args, opts));
const readJson = (...segs) => JSON.parse(fs.readFileSync(path.join(...segs), "utf8"));

function cleanHostEnv(extraEnv = {}) {
  const env = {};
  for (const [key, val] of Object.entries(ORIG_ENV)) if (!key.startsWith("METAFS_")) env[key] = val;
  if (typeof env.PATH === "string") {
    const shimDir = ORIG_ENV.METAFS_GIT_SHIM_DIR || "";
    const realGitDir = ORIG_ENV.METAFS_GIT_SHIM_REAL_GIT ? path.dirname(ORIG_ENV.METAFS_GIT_SHIM_REAL_GIT) : "";
    const filtered = env.PATH.split(path.delimiter).filter((d) => d && d !== shimDir && !d.includes(`${path.sep}.metafs${path.sep}shims`));
    if (realGitDir && !filtered.includes(realGitDir)) filtered.push(realGitDir);
    env.PATH = filtered.join(path.delimiter);
  }
  for (const [k, v] of Object.entries(extraEnv)) {
    if (v === undefined || v === null) delete env[k];
    else env[k] = String(v);
  }
  return env;
}

function withTestEnv(extraEnv, fn) {
  const target = cleanHostEnv(extraEnv), prev = { ...process.env };
  for (const k of Object.keys(process.env)) delete process.env[k];
  Object.assign(process.env, target);
  try {
    return fn();
  } finally {
    for (const k of Object.keys(process.env)) delete process.env[k];
    Object.assign(process.env, prev);
  }
}

function runHookProcess(scriptRel, cliArgs, payload, extraEnv = {}) {
  const stdout = runSubprocess(process.execPath, [path.join(PLUGIN_DIR, "scripts", scriptRel), ...cliArgs], {
    cwd: PLUGIN_DIR,
    input: JSON.stringify(payload),
    encoding: "utf8",
    env: cleanHostEnv(extraEnv),
    timeout: 5000,
  });
  return JSON.parse(stdout.trim());
}

class McpClient {
  constructor(env) {
    subprocessSpawns += 1;
    this.child = spawn(process.execPath, [path.join(PLUGIN_DIR, "scripts", "mcp-server.mjs")], {
      cwd: PLUGIN_DIR,
      env: cleanHostEnv(env),
      stdio: ["pipe", "pipe", "pipe"],
    });
    this.stderr = "";
    this.child.stderr.on("data", (d) => { this.stderr += d.toString("utf8"); });
    this.pending = new Map();
    this.nextId = 1;
    this.rl = readline.createInterface({ input: this.child.stdout, crlfDelay: Infinity });
    this.rl.on("line", (line) => {
      const trimmed = line.trim();
      if (!trimmed) return;
      const msg = JSON.parse(trimmed);
      if (msg.id !== undefined && this.pending.has(msg.id)) {
        const resolve = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        resolve(msg);
      }
    });
  }

  request(method, params) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`MCP timeout for ${method}; stderr=${this.stderr}`));
      }, 15000);
      this.pending.set(id, (msg) => { clearTimeout(timer); resolve(msg); });
      this.child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    });
  }

  callTool(name, args) {
    return this.request("tools/call", { name, arguments: args });
  }

  notify(method, params) {
    this.child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", method, params })}\n`);
  }

  close() {
    this.rl.close();
    this.child.stdin.end();
    this.child.kill();
  }
}

function testBundleAndStudioParity() {
  const manifest = readJson(PLUGIN_DIR, "plugin.json");
  for (const key of Object.keys(manifest)) assert.ok(ALLOWED_PLUGIN_KEYS.has(key), `Unexpected plugin.json key: ${key}`);
  assert.equal(manifest.name, "metafs");
  assert.equal(manifest.suggestedPrompts.length, 3);
  assert.ok(fs.existsSync(path.join(PLUGIN_DIR, manifest.logo)), "logo asset missing");

  const rulesText = fs.readFileSync(path.join(PLUGIN_DIR, "rules", "AGENTS.md"), "utf8");
  assert.ok(!rulesText.startsWith("---") && rulesText.trim().split("\n").length <= 15);

  const standaloneSkill = fs.readFileSync(path.join(REPO_ROOT, "skills", "metafs", "SKILL.md"), "utf8").replace(/^name: metafs$/m, "name: metafs-workspace");
  const pluginWorkspaceSkill = fs.readFileSync(path.join(PLUGIN_DIR, "skills", "metafs-workspace", "SKILL.md"), "utf8");
  assert.equal(pluginWorkspaceSkill, standaloneSkill, "metafs-workspace SKILL.md drifted from skills/metafs/SKILL.md");
  assert.ok(standaloneSkill.includes("`snap` saves **tracked and non-ignored untracked files**") && !standaloneSkill.includes("tracked files only"));

  assert.ok(new RegExp(readJson(PLUGIN_DIR, "hooks.json")["metafs-no-worktree"].PreToolUse[0].matcher).test("NotebookEdit"));
  readJson(PLUGIN_DIR, "mcp_config.json");
  for (const sub of [".claude-plugin", ".codex-plugin"]) {
    const m = readJson(PLUGIN_DIR, sub, "plugin.json");
    assert.equal(m.name, "metafs");
    assert.equal(m.version, manifest.version);
  }
  readJson(PLUGIN_DIR, ".codex-plugin", "mcp.json");
  assert.ok(new RegExp(readJson(PLUGIN_DIR, "hooks", "hooks.json").hooks.PreToolUse[0].matcher).test("NotebookEdit"));
  assert.ok(new RegExp(readJson(PLUGIN_DIR, "templates", "codex-hooks.json").hooks.PreToolUse[0].matcher).test("NotebookEdit"));
  assert.equal(readJson(REPO_ROOT, ".claude-plugin", "marketplace.json").plugins?.[0]?.version, manifest.version);
  readJson(REPO_ROOT, ".agents", "plugins", "marketplace.json");

  for (const [label, relPath] of [
    ["studio.ts", path.join(PLUGIN_DIR, "studio-ui", "src", "studio.ts")],
    ["dist/studio.html", path.join(PLUGIN_DIR, "dist", "studio.html")],
  ]) {
    const text = fs.readFileSync(relPath, "utf8");
    assert.ok(text.includes("@cursor") && text.includes("@ckpt-"), `${label} missing v2 selectors`);
    assert.ok(!text.includes("@head") && !text.includes("ws@1") && !text.includes("ws@seq"), `${label} contains stale v1 selector`);
    assert.ok(text.includes("Message *") && text.includes("Commit message *"), `${label} missing required message markers`);
  }

  const pluginReadme = fs.readFileSync(path.join(PLUGIN_DIR, "README.md"), "utf8");
  for (const staleRef of [
    "MetaFSPreToolJail.tla",
    "v2.0.0",
    "DESIGN.md",
    "JSON_SCHEMA_V1.md",
    "RFC_V2_DOMAIN_MODEL.md",
    "RFC_LOCAL_STORAGE_AND_SLOTS.md",
  ]) {
    assert.ok(!pluginReadme.includes(staleRef), `plugins/metafs/README.md contains broken/stale reference: ${staleRef}`);
  }

  const buildReleaseSh = fs.readFileSync(path.join(REPO_ROOT, "scripts", "build_release.sh"), "utf8");
  for (const extDoc of ["docs/AGENT_INSTALL.md", "docs/JSON_SCHEMA_V2.md"]) {
    assert.ok(buildReleaseSh.includes(extDoc), `scripts/build_release.sh missing external doc: ${extDoc}`);
  }
  for (const retiredDoc of ["DESIGN.md", "JSON_SCHEMA_V1.md", "RFC_V2_DOMAIN_MODEL.md", "RFC_LOCAL_STORAGE_AND_SLOTS.md", "ZIG_CONVENTIONS.md", "docs/internal"]) {
    assert.ok(!buildReleaseSh.includes(retiredDoc), `scripts/build_release.sh must not package retired/internal doc: ${retiredDoc}`);
  }
  console.log("PASS 1/5: plugin bundle schema (AGY/Claude/Codex), Studio UI v2 selectors, doc hygiene, and SKILL.md parity");
}

function testInProcessUnifiedGuardrails(tmpRoot, metafsBin) {
  const fakeHome = path.join(tmpRoot, "home"), fakeMetafsHome = path.join(fakeHome, ".metafs");
  const fakePluginsDir = path.join(fakeHome, ".gemini", "config", "plugins", "metafs", "scripts");
  const jailCacheDir = path.join(tmpRoot, "jail-cache"), nonMetafsDir = path.join(tmpRoot, "plain-dir"), crossCallerDir = path.join(tmpRoot, "other-caller");
  const hostDir = path.join(fakeHome, "prj", "my repo"), symHost = path.join(fakeHome, "prj", "sym-repo"), metaDir = path.join(hostDir, ".metafs");
  const wsName = "w-self", wsNode = "ws_self";
  const workDir = path.join(metaDir, "nodes", wsNode, "work"), otherWorkDir = path.join(metaDir, "nodes", "ws_other", "work");
  const runtimeOwn = path.join(metaDir, "runtime", wsNode);
  const extWorkDir = path.join(tmpRoot, "ext-ws", "ws_ext", "work"), extRuntime = path.join(metaDir, "runtime", "ws_ext");

  for (const d of [
    fakePluginsDir, jailCacheDir, nonMetafsDir, crossCallerDir,
    path.join(hostDir, ".git"), path.join(metaDir, ".git"), path.join(metaDir, "locks"), path.join(metaDir, "warm"),
    path.join(workDir, "sub dir"), path.join(workDir, "sub"), path.join(workDir, "a:b"), path.join(workDir, "data"),
    otherWorkDir, runtimeOwn, extWorkDir, extRuntime, fakeMetafsHome,
  ]) fs.mkdirSync(d, { recursive: true });

  for (const [f, body] of [
    [path.join(hostDir, "app.txt"), "host\n"],
    [path.join(hostDir, ".git", "HEAD"), "ref: refs/heads/main\n"],
    [path.join(metaDir, ".git", "HEAD"), "ref: refs/heads/shield\n"],
    [path.join(metaDir, "nodes", ".git"), "gitdir: /invalid/metafs-barrier\n"],
    [path.join(metaDir, "state.db"), "db\n"],
    [path.join(metaDir, "state.db-wal"), "wal\n"],
    [path.join(metaDir, "locks", "store.lock"), ""],
    [path.join(metaDir, "warm", "entry"), "warm\n"],
    [path.join(workDir, "app.txt"), "work\n"],
    [path.join(otherWorkDir, "other.txt"), "secret\n"],
    [path.join(runtimeOwn, "bindings.json"), JSON.stringify({ slot: 1, ports: { api: { value: 18080 } } })],
    [path.join(extRuntime, "bindings.json"), JSON.stringify({ slot: 2 })],
    [path.join(fakeMetafsHome, "state.db"), "hdb\n"],
    [path.join(fakeMetafsHome, "resources.db"), "rdb\n"],
    [path.join(fakePluginsDir, "pre-tool-use.mjs"), "// hook\n"],
  ]) fs.writeFileSync(f, body);

  fs.symlinkSync(hostDir, symHost);
  fs.symlinkSync(path.join(hostDir, "app.txt"), path.join(workDir, "link_to_host"));
  fs.symlinkSync(path.join(hostDir, "missing.txt"), path.join(workDir, "dangling_to_host"));
  fs.symlinkSync(path.join(hostDir, ".git"), path.join(workDir, "link_to_git"));
  fs.symlinkSync(hostDir, path.join(workDir, "dir_link"));
  fs.symlinkSync(path.join(workDir, "loop_b"), path.join(workDir, "loop_a"));
  fs.symlinkSync(path.join(workDir, "loop_a"), path.join(workDir, "loop_b"));

  const baseEnv = { HOME: fakeHome, METAFS_HOME: fakeMetafsHome, METAFS_JAIL_CACHE_DIR: jailCacheDir, METAFS_BIN: metafsBin };
  const wsEnv = { ...baseEnv, METAFS_NODE_ID: wsNode, METAFS_WORK_DIR: workDir, METAFS_BINDINGS_FILE: path.join(runtimeOwn, "bindings.json") };
  const extEnv = { ...baseEnv, METAFS_NODE_ID: "ws_ext", METAFS_WORK_DIR: extWorkDir, METAFS_BINDINGS_FILE: path.join(extRuntime, "bindings.json") };
  const hostReal = fs.realpathSync(hostDir);
  const jailMarker = `[metafs-jail v1 ws=${wsName} node=${wsNode} shim=readonly host=${encodeURIComponent(hostDir)} work=${encodeURIComponent(workDir)}]`;

  // SessionStart & SubagentStart context helpers
  withTestEnv(baseEnv, () => {
    assert.equal(buildSessionContext(nonMetafsDir, { harness: "agy" }), null);
    assert.equal(buildSubagentContext(nonMetafsDir), null);
    assert.match(buildSubagentContext(workDir) || "", /inferred from cwd[\s\S]*ws_self/);
    assert.match(buildSubagentContext(hostDir) || "", /Repo initialized/);
  });
  withTestEnv({ ...wsEnv, METAFS_SLOT: "1", METAFS_NAMESPACE: "ws_1", METAFS_PORT_BASE: "18080", METAFS_PORT_STRIDE: "10" }, () => {
    assert.match(buildSessionContext(workDir, { harness: "agy" }) || "", /node=ws_self slot=1 ns=ws_1 port_range=18080\.\.18089 ports=\[api:18080\]/);
    assert.match(buildSubagentContext(workDir) || "", /metafs create <child> --from <my-ws>/);
  });

  // Birth-marker transcript lifecycle (coordinator immunity, delayed birth, malformed fail-closed)
  const writeTranscript = (name, lines) => {
    const p = path.join(tmpRoot, name);
    fs.writeFileSync(p, `${lines.map((l) => JSON.stringify(l)).join("\n")}\n`, "utf8");
    return p;
  };
  const coordTranscript = writeTranscript("coord.jsonl", [
    { source: "SYSTEM_SDK", type: "SYSTEM_MESSAGE", content: "SessionStart" },
    { source: "USER", type: "USER_MESSAGE", content: "spawn worker" },
    { source: "MODEL", type: "PLANNER_RESPONSE", content: `brief:\n${jailMarker}` },
    { source: "SYSTEM", type: "SYSTEM_MESSAGE", content: `[Message] timestamp=2027-01-01T00:00:00Z sender=sub content=${jailMarker}` },
  ]);
  const genericTranscript = writeTranscript("generic.jsonl", [
    { source: "SYSTEM", type: "GENERIC", content: `[Message] timestamp=2027-01-01T00:00:00Z sender=c content=${jailMarker}` },
  ]);
  const delayedTranscript = writeTranscript("delayed.jsonl", Array.from({ length: 6 }, (_, i) => ({ source: "SYSTEM_SDK", type: "SYSTEM_MESSAGE", content: `hook ${i}` })));
  const badMarkerTranscript = writeTranscript("bad.jsonl", [
    { source: "SYSTEM", type: "SYSTEM_MESSAGE", content: `[Message] sender=c content=[metafs-jail v1 ws=../bad node=x shim=readonly host=${encodeURIComponent(hostDir)} work=${encodeURIComponent(workDir)}]` },
  ]);
  const jailedTranscript = writeTranscript("jailed.jsonl", [
    { source: "SYSTEM", type: "SYSTEM_MESSAGE", content: `[Message] timestamp=2027-01-01T00:00:00Z sender=c content=${jailMarker}\nIsolated.` },
  ]);

  withTestEnv(baseEnv, () => {
    for (const [conv, tp] of [["conv-coord", coordTranscript], ["conv-generic", genericTranscript]]) {
      assert.deepEqual(evaluatePreToolUse({ harness: "agy", conversationId: conv, transcriptPath: tp, cwd: hostDir, toolName: "edit_file", args: { Path: path.join(hostDir, "app.txt") } }), { decision: "allow" });
    }
    fs.rmSync(path.join(jailCacheDir, "conv-coord.json"), { force: true });
    assert.deepEqual(evaluatePreToolUse({ harness: "agy", conversationId: "conv-coord", transcriptPath: coordTranscript, cwd: hostDir, toolName: "edit_file", args: { Path: path.join(hostDir, "app.txt") } }), { decision: "allow" });

    assert.equal(evaluatePreToolUse({ harness: "agy", conversationId: "conv-delayed", transcriptPath: delayedTranscript, cwd: hostDir, toolName: "read_file", args: { Path: path.join(hostDir, "app.txt") } }).decision, "allow");
    assert.equal(fs.existsSync(path.join(jailCacheDir, "conv-delayed.json")), false);
    fs.appendFileSync(delayedTranscript, `${JSON.stringify({ source: "SYSTEM", type: "SYSTEM_MESSAGE", content: `[Message] sender=c content=${jailMarker}` })}\n`);
    assert.equal(
      evaluatePreToolUse({ harness: "agy", conversationId: "conv-delayed", transcriptPath: delayedTranscript, cwd: hostDir, toolName: "write_file", args: { Path: path.join(hostDir, "app.txt") } }).overwrite?.Path,
      path.join(workDir, "app.txt")
    );
    assert.equal(evaluatePreToolUse({ harness: "agy", conversationId: "conv-bad", transcriptPath: badMarkerTranscript, cwd: hostDir, toolName: "edit_file", args: { Path: path.join(hostDir, "app.txt") } }).decision, "deny");
  });

  // Declarative Unified Guardrail Table: [mode, tool, args, expectDecision, opts]
  const modes = {
    uninit: { env: baseEnv, harness: "agy", cwd: nonMetafsDir },
    agyHost: { env: baseEnv, harness: "agy", cwd: hostDir },
    agyJail: { env: baseEnv, harness: "agy", cwd: hostDir, conversationId: "conv-jailed", transcriptPath: jailedTranscript },
    agyJailCross: { env: baseEnv, harness: "agy", cwd: crossCallerDir, conversationId: "conv-jailed", transcriptPath: jailedTranscript },
    ccHost: { env: baseEnv, harness: "claude", cwd: hostDir },
    ccHostTmp: { env: baseEnv, harness: "claude", cwd: os.tmpdir() },
    ccWsEnv: { env: wsEnv, harness: "claude", cwd: workDir },
    ccWsHostCwd: { env: wsEnv, harness: "claude", cwd: hostDir },
    ccWsInferred: { env: baseEnv, harness: "claude", cwd: workDir },
    ccExtWork: { env: extEnv, harness: "claude", cwd: extWorkDir },
  };
  const NO_SLOT_PFX = `metafs exec ${wsName} --no-slot --git-shim=readonly -- sh -c `;
  const POOLED_PFX = `metafs exec ${wsName} --git-shim=readonly -- sh -c `;

  const matrix = [
    // Non-MetaFS repo
    ["uninit", "run_command", { CommandLine: "git worktree add ../wt feat" }, "allow"],
    ["uninit", "EnterWorktree", {}, "allow"],

    // Host mode worktree / isolation / control-plane & outer-exec clobber guards (AGY + Claude/Codex)
    ["agyHost", "run_command", { CommandLine: "git status --short" }, "allow"],
    ["agyHost", "run_command", { CommandLine: 'echo "git worktree add ../x"' }, "allow"],
    ["agyHost", "run_command", { CommandLine: "git commit -m \"$(cat <<'EOF'\nfix: don't git worktree add\nEOF\n)\"" }, "allow"],
    ["agyHost", "run_command", { CommandLine: "git worktree add ../wt feat" }, "deny", { match: "metafs_prepare_worker" }],
    ["agyHost", "run_command", { CommandLine: `sh -c 'git -C "${hostDir}" worktree add ../wt'` }, "deny"],
    ["agyHost", "run_command", { CommandLine: `echo "$(git -C '${hostDir}' worktree add ../wt)"` }, "deny"],
    ["agyHost", "swarm", { action: "add", name: "w1", workspace: "share" }, "deny"],
    ["agyHost", "swarm", { action: "add", name: "w1", workspace: "inherit" }, "allow"],
    ["agyHost", "invoke_subagent", { TypeName: "self", Workspace: "branch" }, "deny"],
    ["agyHost", "invoke_subagent", { TypeName: "self", Workspace: "inherit" }, "allow"],
    ["agyHost", "run_command", { CommandLine: "metafs exec w1 --git-shim=readonly -- echo hi > README.md" }, "deny", { match: "sh -c" }],
    ["agyHost", "run_command", { CommandLine: `(cd "${workDir}" && metafs exec w1 -- echo hi) > README.md` }, "deny", { match: "sh -c" }],
    ["agyHost", "run_command", { CommandLine: "metafs exec w1 -- ls | tee files.txt" }, "deny", { match: "sh -c" }],
    ["agyHost", "run_command", { CommandLine: "metafs exec w1 -- npm test > ~/out.log" }, "allow"],
    ["agyHost", "run_command", { CommandLine: 'LOG=$(mktemp); metafs exec w1 -- npm test > "$LOG"' }, "allow"],
    ["ccHost", "EnterWorktree", {}, "deny"],
    ["ccHost", "Agent", { isolation: "worktree" }, "deny"],
    ["ccHost", "Task", { isolation: "worktree" }, "deny"],
    ["ccHost", "exec_command", { cmd: "git worktree add ../wt feat" }, "deny"],
    ["ccHostTmp", "Bash", { command: `git -C "${hostDir}" worktree add ../wt` }, "deny"],
    ["ccHostTmp", "Bash", { command: `git -C "${workDir}" init` }, "deny"],
    ["ccHost", "Bash", { command: "metafs exec w1 --no-slot -- /usr/bin/git init ." }, "deny"],
    ["ccHost", "Bash", { command: "metafs exec w1 --no-slot -- git init /tmp/scratch-repo" }, "allow"],
    ["ccHost", "Bash", { command: "metafs exec n1 -- npm test > ~/.metafs/state.db" }, "deny"],
    ["ccHost", "Bash", { command: "metafs exec n1 -- npm test > ~/.gemini/config/plugins/metafs/pwn.js" }, "deny"],
    ["ccHost", "Write", { file_path: path.join(metaDir, "config.json") }, "allow"],
    ["ccHostTmp", "Write", { file_path: path.join(metaDir, "config.json") }, "allow"],
    ["ccHost", "Write", { file_path: path.join(workDir, "app.txt") }, "allow"],
    ["ccHost", "Write", { file_path: path.join(hostDir, "src", "app.js") }, "allow"],
    ["ccHost", "Write", { file_path: path.join(metaDir, "state.db") }, "deny"],
    ["ccHostTmp", "Write", { file_path: path.join(metaDir, "state.db") }, "deny"],
    ["ccHost", "Write", { file_path: path.join(runtimeOwn, "bindings.json") }, "deny"],
    ["ccHost", "Write", { file_path: path.join(metaDir, "nodes", ".git") }, "deny"],
    ["ccHostTmp", "Write", { file_path: path.join(fakeMetafsHome, "resources.db") }, "deny"],

    // Jailed AGY file remap, symlink escapes, control-plane & agy-fast boundaries
    ["agyJail", "read_file", { Path: path.join(hostDir, "app.txt") }, "allow", { overwrite: { Path: path.join(workDir, "app.txt") } }],
    ["agyJail", "edit_file", { Path: path.join(hostDir, "app.txt") }, "allow", { overwrite: { Path: path.join(workDir, "app.txt") } }],
    ["agyJail", "read_file", { Path: path.join(hostReal, "app.txt") }, "allow", { overwrite: { Path: path.join(workDir, "app.txt") } }],
    ["agyJail", "NotebookEdit", { notebook_path: path.join(hostDir, "nb.ipynb") }, "allow", { overwrite: { notebook_path: path.join(workDir, "nb.ipynb") } }],
    ["agyJail", "edit_file", { Path: path.join(workDir, "app.txt") }, "allow", { noOverwrite: true }],
    ["agyJail", "read_file", { Path: path.join(runtimeOwn, "bindings.json") }, "allow", { noOverwrite: true }],
    ["agyJail", "write_file", { Path: path.join(runtimeOwn, "bindings.json") }, "deny"],
    ["agyJail", "edit_file", { Path: path.join(hostDir, ".git", "HEAD") }, "deny"],
    ["agyJail", "read_file", { Path: path.join(metaDir, "state.db") }, "deny"],
    ["agyJail", "write_file", { Path: path.join(metaDir, "state.db-wal") }, "deny"],
    ["agyJail", "read_file", { Path: path.join(metaDir, "locks", "store.lock") }, "deny"],
    ["agyJail", "read_file", { Path: path.join(metaDir, "nodes", ".git") }, "deny"],
    ["agyJail", "read_file", { Path: path.join(metaDir, ".git", "HEAD") }, "deny"],
    ["agyJail", "read_file", { Path: path.join(metaDir, "warm", "entry") }, "deny"],
    ["agyJail", "read_file", { Path: path.join(otherWorkDir, "other.txt") }, "deny"],
    ["agyJail", "write_file", { Path: path.join(otherWorkDir, "other.txt") }, "deny"],
    ["agyJail", "read_file", { Path: path.join(fakeMetafsHome, "state.db") }, "deny"],
    ["agyJail", "read_file", { Path: path.join(fakeMetafsHome, "resources.db") }, "deny"],
    ["agyJail", "write_file", { Path: path.join(fakePluginsDir, "pre-tool-use.mjs") }, "deny"],
    ["agyJail", "write_file", { Path: "/tmp/metafs-jail-escape.txt" }, "deny"],
    ["agyJail", "edit_file", { Replacement: "x" }, "deny"],
    ["agyJail", "write_file", { Path: path.join(workDir, "link_to_host") }, "deny"],
    ["agyJail", "write_file", { Path: path.join(workDir, "dangling_to_host") }, "deny"],
    ["agyJail", "read_file", { Path: path.join(workDir, "link_to_git", "HEAD") }, "deny"],
    ["agyJail", "edit_file", { Path: path.join(hostDir, "dir_link", "app.txt") }, "deny"],
    ["agyJail", "write_file", { Path: path.join(workDir, "loop_a") }, "deny"],
    ["agyJail", "mcp_agy-fast_fast_apply_edits", { cwd: hostDir, edits: [{ path: path.join(hostDir, "a.ts"), hunks: [] }] }, "allow", { overwrite: { cwd: workDir, edits: [{ path: path.join(workDir, "a.ts"), hunks: [] }] } }],
    ["agyJail", "mcp_agy-fast_fast_read_slices", { cwd: hostDir, lineRanges: [`${path.join(hostDir, "app.txt")}:1-5,10-20`] }, "allow", { overwrite: { cwd: workDir, lineRanges: [`${path.join(workDir, "app.txt")}:1-5,10-20`] } }],
    ["agyJail", "mcp_agy-fast_fast_run_checks", { commands: [{ command: "echo x" }] }, "deny"],
    ["agyJail", "mcp_agy-fast_fast_apply_edits", { cwd: workDir, edits: [{ path: "app.txt" }], verify: "echo x" }, "deny"],
    ["agyJail", "mcp_agy-fast_fast_apply_edits", { cwd: workDir, edits: [{ path: "../../ws_other/work/x.ts" }] }, "deny"],
    ["agyJail", "mcp_agy-fast_fast_batch_search", { cwd: workDir, queries: [{ type: "git", pattern: "-C /host status" }] }, "deny"],
    ["agyJail", "invoke_subagent", { TypeName: "self", Workspace: "inherit" }, "deny"],
    ["agyJail", "run_workflow", { Script: "pass" }, "deny"],
    ["agyJail", "swarm", { action: "add", workspace: "inherit" }, "deny"],
    ["agyJail", "mcp_metafs_core_metafs_prepare_worker", { name: "x" }, "deny"],
    ["agyJail", "call_mcp_tool", { ServerName: "metafs_core", ToolName: "metafs_overview" }, "deny"],
    ["agyJail", "call_mcp_tool", { ServerName: "agy-fast_fast", ToolName: "fast_run_checks" }, "deny"],
    ["agyJail", "call_mcp_tool", { ServerName: "docs_search", ToolName: "query" }, "allow"],

    // Jailed AGY shell wrapping (--no-slot vs pooled, direct passthrough, metafs log/status allow, control-plane & traversal blocks)
    ["agyJail", "run_command", { CommandLine: "rg -n foo src/ | head -n 20" }, "allow", { cmdPrefix: NO_SLOT_PFX }],
    ["agyJail", "run_command", { CommandLine: "ls -la && git status --short" }, "allow", { cmdPrefix: NO_SLOT_PFX }],
    ["agyJail", "run_command", { CommandLine: "find src -name '*.zig'" }, "allow", { cmdPrefix: NO_SLOT_PFX }],
    ["agyJail", "run_command", { CommandLine: "sed -n '1,20p' a.zig" }, "allow", { cmdPrefix: NO_SLOT_PFX }],
    ["agyJail", "run_command", { command: "echo hi" }, "allow", { cmdKey: "command", cmdPrefix: NO_SLOT_PFX }],
    ["agyJail", "run_command", { CommandLine: "zig build test" }, "allow", { cmdPrefix: POOLED_PFX }],
    ["agyJail", "run_command", { CommandLine: "echo hi > out.txt" }, "allow", { cmdPrefix: POOLED_PFX }],
    ["agyJail", "run_command", { CommandLine: "find . -delete" }, "allow", { cmdPrefix: POOLED_PFX }],
    ["agyJail", "run_command", { CommandLine: "sed -i '' 's/a/b/' a.txt" }, "allow", { cmdPrefix: POOLED_PFX }],
    ["agyJail", "run_command", { CommandLine: 'echo "$(zig build)"' }, "allow", { cmdPrefix: POOLED_PFX }],
    ["agyJail", "run_command", { CommandLine: "env -C /tmp zig build" }, "allow", { cmdPrefix: POOLED_PFX }],
    ["agyJail", "run_command", { CommandLine: `metafs status ${wsName} --json | jq -r '.data.state'` }, "allow", { noOverwrite: true }],
    ["agyJail", "run_command", { CommandLine: `metafs snap ${wsName} -m "handle a && b | c; .metafs/nodes" --json` }, "allow", { noOverwrite: true }],
    ["agyJail", "run_command", { CommandLine: `metafs snap ${wsName} -m "$(cat <<'EOF'\nfix: don't git worktree add or touch state.db\nEOF\n)" --json` }, "allow", { noOverwrite: true }],
    ["agyJail", "run_command", { CommandLine: `metafs exec --lock gpu:2 --slot-wait-timeout 60 ${wsName} --git-shim=readonly -- ls | head -n 5` }, "allow", { noOverwrite: true }],
    ["agyJail", "run_command", { CommandLine: `metafs env ${wsName} --format json` }, "allow", { noOverwrite: true }],
    ["agyJail", "run_command", { CommandLine: `metafs log ${wsName} --limit 25 --json` }, "allow", { noOverwrite: true }],
    ["agyJail", "run_command", { CommandLine: `metafs log ${wsName} --limit=500 --json` }, "allow", { noOverwrite: true }],
    ["agyJail", "run_command", { CommandLine: "metafs leases --json" }, "allow", { noOverwrite: true }],
    ["agyJail", "run_command", { CommandLine: `metafs diff ${wsName}@base..${wsName} | rg "^\\+" | wc -l` }, "allow", { noOverwrite: true }],
    ["agyJail", "run_command", { CommandLine: `metafs exec ${wsName} --git-shim=readonly -- echo hi > README.md` }, "allow", { cmdPrefix: NO_SLOT_PFX }],
    ["agyJailCross", "run_command", { CommandLine: "echo cross" }, "allow", { overwrite: { CommandLine: `cd '${hostReal}' && ${NO_SLOT_PFX}'echo cross'` } }],
    ["agyJailCross", "run_command", { CommandLine: `metafs snap ${wsName} -m ok --json` }, "allow", { overwrite: { CommandLine: `cd '${hostReal}' && metafs snap ${wsName} -m ok --json` } }],
    ["agyJail", "run_command", { CommandLine: `metafs rm ${wsName} --discard-unexported` }, "deny", { match: "metafs rm" }],
    ["agyJail", "run_command", { CommandLine: "metafs create child --from host" }, "deny"],
    ["agyJail", "run_command", { CommandLine: "metafs update" }, "deny"],
    ["agyJail", "run_command", { CommandLine: "metafs exec other-ws -- ls" }, "deny"],
    ["agyJail", "run_command", { CommandLine: `metafs exec ${wsName} --git-shim=off -- git status` }, "deny"],
    ["agyJail", "run_command", { CommandLine: `metafs exec ${wsName} -- sh -c 'metafs rm ${wsName}'` }, "deny"],
    ["agyJail", "run_command", { CommandLine: `env -i metafs rm ${wsName}` }, "deny"],
    ["agyJail", "run_command", { CommandLine: `if true; then metafs rm ${wsName}; fi` }, "deny"],
    ["agyJail", "run_command", { CommandLine: `cat <<EOF > notes.md\nIt's $(metafs rm ${wsName})\nEOF` }, "deny"],
    ["agyJail", "run_command", { CommandLine: `sh <<'EOF'\nmetafs rm ${wsName}\nEOF` }, "deny"],
    ["agyJail", "run_command", { CommandLine: "metafs log other-ws --json" }, "deny"],
    ["agyJail", "run_command", { CommandLine: `metafs log ${wsName} --limit 0` }, "deny"],
    ["agyJail", "run_command", { CommandLine: `metafs log ${wsName} --limit=501` }, "deny"],
    ["agyJail", "run_command", { CommandLine: `metafs log ${wsName} --bogus` }, "deny"],
    ["agyJail", "run_command", { CommandLine: "rm -f ../../../../app.txt" }, "deny", { match: "../../../../app.txt" }],
    ["agyJail", "run_command", { CommandLine: `cat "${workDir}/sub dir/../../../../../README.md"` }, "deny"],
    ["agyJail", "run_command", { CommandLine: `cat "${workDir}/a:b/../../../../../app.txt"` }, "deny"],
    ["agyJail", "run_command", { CommandLine: `PATH="${workDir}/bin:${hostDir}/bin" ls` }, "deny"],
    ["agyJail", "run_command", { CommandLine: 'cat .meta"fs"/state.db' }, "deny"],
    ["agyJail", "run_command", { CommandLine: "cat ro-gitdir/HEAD" }, "deny"],
    ["agyJail", "run_command", { CommandLine: 'cat ~/prj/"my repo"/app.txt' }, "deny"],
    ["agyJail", "run_command", { CommandLine: "cat $METAFS_HOME/state.db" }, "deny"],
    ["agyJail", "run_command", { CommandLine: "(cd sub && make) > ../index" }, "deny"],
    ["agyJail", "run_command", { CommandLine: "cd - && ls" }, "deny"],
    ["agyJail", "run_command", { CommandLine: "git init" }, "deny"],
    ["agyJail", "run_command", { CommandLine: `cat "${workDir}/sub dir/notes.md"` }, "allow"],
    ["agyJail", "run_command", { CommandLine: "cd sub && ls && cd -" }, "allow"],
    ["agyJail", "run_command", { CommandLine: 'rg "state.db" src/ && git diff v2.0.2..HEAD' }, "allow"],
    ["agyJail", "run_command", { CommandLine: "cat >> .gitignore <<'EOF'\n.metafs/\nstate.db\nEOF" }, "allow"],
    ["agyJail", "run_command", { CommandLine: "git init /tmp/scratch-repo" }, "allow"],

    // Claude / Codex workspace guardrails (METAFS_NODE_ID, symlinked repo, inferred cwd, host-cwd protection, external METAFS_WORK_DIR)
    ["ccWsEnv", "Write", { file_path: path.join(symHost, ".metafs", "nodes", wsNode, "work", "app.js") }, "allow"],
    ["ccWsEnv", "Write", { file_path: path.join(workDir, "data", "state.db") }, "allow"],
    ["ccWsEnv", "Write", { file_path: path.join(symHost, ".metafs", "probe.txt") }, "deny"],
    ["ccWsEnv", "Write", { file_path: path.join(symHost, ".git", "probe.txt") }, "deny"],
    ["ccWsEnv", "Write", { file_path: path.join(symHost, ".metafs", "runtime", wsNode, "bindings.json") }, "deny"],
    ["ccWsEnv", "Write", { file_path: path.join(fakeMetafsHome, "resources.db") }, "deny"],
    ["ccWsEnv", "Write", { file_path: path.join(hostDir, "src", "app.js") }, "deny", { match: path.join(workDir, "src", "app.js") }],
    ["ccWsEnv", "Write", { file_path: path.join(symHost, "src", "app.js") }, "deny", { match: path.join(workDir, "src", "app.js") }],
    ["ccWsInferred", "Write", { file_path: path.join(workDir, "app.js") }, "allow"],
    ["ccWsInferred", "Write", { file_path: path.join(hostDir, "src", "app.js") }, "deny"],
    ["ccWsInferred", "Write", { file_path: path.join(otherWorkDir, "other.txt") }, "deny"],
    ["ccWsInferred", "NotebookEdit", { notebook_path: path.join(hostDir, "nb.ipynb") }, "deny"],
    ["ccWsInferred", "EnterWorktree", {}, "deny"],
    ["ccWsInferred", "Bash", { command: "git init --separate-git-dir=.git /tmp/scratch" }, "deny"],
    ["ccWsInferred", "Bash", { command: "sqlite3 .metafs/state.db" }, "deny"],
    ["ccWsInferred", "Bash", { command: "cd sub || cat ../index" }, "deny"],
    ["ccWsInferred", "Bash", { command: `cat "${runtimeOwn}/bindings.json"` }, "allow"],
    ["ccWsInferred", "Bash", { command: `echo '{}' > "${runtimeOwn}/bindings.json"` }, "deny"],
    ["ccWsHostCwd", "Bash", { command: "echo CLOBBER > README.md" }, "deny", { match: path.join(workDir, "README.md") }],
    ["ccWsHostCwd", "Bash", { command: "rm -f README.md" }, "deny"],
    ["ccWsHostCwd", "Bash", { command: `git -C "${workDir}" diff >out` }, "deny", { match: path.join(workDir, "out") }],
    ["ccWsHostCwd", "Bash", { command: `(cd "${workDir}" && make >out)` }, "allow"],
    ["ccWsHostCwd", "Bash", { command: "metafs status ws_1 --json" }, "allow"],
    ["ccExtWork", "Write", { file_path: path.join(extWorkDir, "app.js") }, "allow"],
    ["ccExtWork", "Write", { file_path: path.join(hostDir, "src", "app.js") }, "deny"],
    ["ccExtWork", "Bash", { command: `rm -f "${hostDir}/app.txt"` }, "deny"],
  ];

  for (let i = 0; i < matrix.length; i += 1) {
    const [mode, tool, args, expect, opts = {}] = matrix[i];
    const m = modes[mode];
    const res = withTestEnv(m.env, () =>
      evaluatePreToolUse({ harness: m.harness, toolName: tool, args, cwd: m.cwd, conversationId: m.conversationId, transcriptPath: m.transcriptPath })
    );
    assert.equal(res.decision, expect, `Matrix[${i}] (${mode} ${tool}) -> ${JSON.stringify(res)}`);
    if (expect === "deny") {
      assert.ok(res.reason?.includes("MetaFS"), `Matrix[${i}] deny missing MetaFS reason: ${JSON.stringify(res)}`);
      if (opts.match) assert.ok(res.reason.includes(opts.match), `Matrix[${i}] reason missing ${opts.match}: ${res.reason}`);
    }
    if (opts.noOverwrite) assert.equal(res.overwrite, undefined, `Matrix[${i}] unexpected overwrite: ${JSON.stringify(res)}`);
    if (opts.overwrite) assert.deepEqual(res.overwrite, opts.overwrite, `Matrix[${i}] overwrite mismatch`);
    if (opts.cmdPrefix) {
      const key = opts.cmdKey || "CommandLine";
      assert.ok(res.overwrite?.[key]?.startsWith(opts.cmdPrefix), `Matrix[${i}] expected ${key} prefix ${opts.cmdPrefix}, got ${JSON.stringify(res.overwrite)}`);
    }
  }

  // git under shim=off stays pooled; 16KB multiline shell guard stays < 10ms; worker brief renders slots/warm_cache; deleted work_path fails closed.
  const shimOff = withTestEnv(baseEnv, () =>
    evaluateJailToolCall("run_command", { CommandLine: "git status" }, { ws: wsName, node: wsNode, host: hostDir, work: workDir, shim: "off" }, hostDir)
  );
  assert.ok(shimOff.overwrite?.CommandLine?.startsWith(`metafs exec ${wsName} --git-shim=off -- sh -c`));

  const envPairs = Array.from({ length: 60 }, (_, i) => `VAR_${i}=val_${i}`).join(" ");
  const pathList = Array.from({ length: 60 }, (_, i) => `${workDir}/dir_${i}/bin`).join(":");
  const bodyLines = Array.from({ length: 180 }, (_, i) => `echo "step ${i}: building src/mod_${i}/file_${i}.zig --flag-${i}=ok" && rg -n "pattern_${i}" src/`);
  const big16kCmd = [
    `env ${envPairs} PATH="${pathList}" zig build test`,
    ...bodyLines,
    "cat <<'EOF' > build-summary.md",
    "Completed 180 steps cleanly; don't use git worktree add; state.db untouched.",
    "EOF",
  ].join("\n");
  assert.ok(Buffer.byteLength(big16kCmd, "utf8") >= 16 * 1024);
  const jailObj = { ws: wsName, node: wsNode, host: hostDir, work: workDir, shim: "readonly" };
  let elapsedMs = 0;
  withTestEnv(baseEnv, () => {
    evaluateJailToolCall("run_command", { CommandLine: "echo warm" }, jailObj, hostDir);
    const t0 = performance.now();
    assert.equal(evaluateJailToolCall("run_command", { CommandLine: big16kCmd }, jailObj, hostDir).decision, "allow");
    assert.equal(detectWorktreeIntercept("run_command", { CommandLine: big16kCmd }, hostDir), null);
    assert.equal(containsForbiddenWorkspaceShellPath(big16kCmd, { hostRoot: hostDir, workRoot: workDir, initialCwd: workDir, node: wsNode }), false);
    elapsedMs = performance.now() - t0;
  });
  assert.ok(elapsedMs < 10, `16KB multiline guard took ${elapsedMs.toFixed(2)}ms (must stay < 10ms)`);

  const brief = buildWorkerBrief({
    name: wsName,
    nodeId: wsNode,
    hostRoot: hostDir,
    workPath: workDir,
    bindings: {
      slot: 0,
      namespace: "ws_0",
      port_base: 20000,
      port_pool: { base: 20000, stride: 16 },
      bindings_file: path.join(runtimeOwn, "bindings.json"),
      slots: { region: "us-east", "server.ip": "10.0.1.10" },
    },
    warmCache: [{ path: "target", status: "hit", reason: "seeded_from_warm" }],
    trajectory: {
      state_digest: "0123456789abcdef0123456789abcdef01234567",
      seeds_digest: "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
      verified_commands: ["zig fmt --check src/", "zig build test"],
      cost_priors: [
        { cmd_id: "c1", cmd_preview: "zig build -Doptimize=ReleaseSafe", runs: 2, max_proc_rss_mb: 2200, max_run_ms: 8000, recommended_max_jobs: 4 },
        { cmd_id: "c2", cmd_preview: "zig fmt --check src/", runs: 5, max_proc_rss_mb: 120, max_run_ms: 50, recommended_max_jobs: 8 },
      ],
    },
    ownerScope: "src/",
    doneCriteria: "pass tests",
    mode: "subagent",
  });
  assert.ok(brief.includes("region=us-east") && brief.includes("server.ip=10.0.1.10") && brief.includes("- Warm cache: target=hit(seeded_from_warm)"));
  assert.ok(
    brief.includes(
      "- Verified at birth (state=`0123456789ab`, seeds=`fedcba987654`, shim=`readonly`): `zig fmt --check src/`, `zig build test` — skip ONLY exact matching command(s) while workspace files, local seeds, `--git-shim`, and OS env/toolchain remain unchanged (re-check `metafs status w-self --json` if anything changed; MetaFS does not fingerprint external env/PATH)."
    )
  );
  assert.ok(brief.includes("- Workload cost priors: `zig build -Doptimize=ReleaseSafe` (peak_rss=2200MB -> recommend `--jobs <=4`) (cap `--jobs` to avoid OOM/thrashing)."));
  assert.ok(!brief.includes("peak_rss=120MB"));
  assert.equal(sanitizeCommandPreview(["env", "SECRET_KEY=abc", "zig", "build"]), "env SECRET_KEY=*** zig build");
  assert.notEqual(computeCommandId(["a b", "c"]), computeCommandId(["a", "b c"]));
  assert.notEqual(computeScopedCommandId("readonly", ["git", "status"]), computeScopedCommandId("off", ["git", "status"]));

  fs.rmSync(workDir, { recursive: true, force: true });
  withTestEnv(baseEnv, () => {
    for (const [tool, args] of [
      ["edit_file", { Path: path.join(hostDir, "app.txt") }],
      ["read_file", { Path: path.join(hostDir, "app.txt") }],
      ["run_command", { CommandLine: "echo hi" }],
    ]) {
      assert.equal(
        evaluatePreToolUse({ harness: "agy", conversationId: "conv-jailed", transcriptPath: jailedTranscript, cwd: hostDir, toolName: tool, args }).decision,
        "deny",
        `deleted work_path must fail closed on ${tool}`
      );
    }
  });
  console.log(`PASS 2/5: unified in-process guardrail matrix (${matrix.length} rows, 16KB guard=${elapsedMs.toFixed(2)}ms < 10ms)`);
}

function testHookSubprocessSmokes(tmpRoot, repoDir, testEnv) {
  const callLog = path.join(tmpRoot, "metafs-calls.log");
  const loggedBin = path.join(tmpRoot, "logged-metafs.sh");
  fs.writeFileSync(loggedBin, `#!/bin/sh\nprintf '%s\\n' "$*" >> "${callLog}"\nexec "${testEnv.METAFS_BIN}" "$@"\n`, { mode: 0o755 });

  // 1. session-start.mjs (AGY) -> 1-spawn fast path when workspace count == 0
  const agySs = runHookProcess("session-start.mjs", [], { cwd: repoDir, workspacePaths: [repoDir] }, { ...testEnv, METAFS_BIN: loggedBin });
  assert.match(agySs.injectSteps?.[0]?.systemMessage?.systemMessage || "", /Repo initialized.*workspaces=0 \[none\]/);
  assert.deepEqual(fs.readFileSync(callLog, "utf8").trim().split("\n").filter(Boolean), ["ls --json"]);

  // 2. pre-tool-use.mjs (AGY host deny)
  const agyHostPre = runHookProcess("pre-tool-use.mjs", [], { cwd: repoDir, toolCall: { name: "run_command", args: { CommandLine: "git worktree add ../wt feat" } } }, testEnv);
  assert.equal(agyHostPre.decision, "deny");

  // 3. pre-tool-use.mjs (AGY jailed remap + debug log)
  const smokeWork = path.join(repoDir, ".metafs", "nodes", "ws_smoke", "work");
  fs.mkdirSync(smokeWork, { recursive: true });
  const hookLog = path.join(tmpRoot, "hook-debug.jsonl");
  const smokeMarker = `[metafs-jail v1 ws=w-smoke node=ws_smoke shim=readonly host=${encodeURIComponent(repoDir)} work=${encodeURIComponent(smokeWork)}]`;
  const smokeTp = path.join(tmpRoot, "smoke-sub.jsonl");
  fs.writeFileSync(smokeTp, `${JSON.stringify({ source: "SYSTEM", type: "SYSTEM_MESSAGE", content: `[Message] sender=c content=${smokeMarker}` })}\n`);
  const agyJailPre = runHookProcess(
    "pre-tool-use.mjs",
    [],
    { cwd: repoDir, conversationId: "conv-smoke", transcriptPath: smokeTp, toolCall: { name: "edit_file", args: { Path: path.join(repoDir, "hello.txt") } } },
    { ...testEnv, METAFS_JAIL_CACHE_DIR: path.join(tmpRoot, "smoke-cache"), METAFS_PLUGIN_HOOK_LOG: hookLog }
  );
  assert.deepEqual(agyJailPre, { decision: "allow", overwrite: { Path: path.join(smokeWork, "hello.txt") } });
  assert.equal(JSON.parse(fs.readFileSync(hookLog, "utf8").trim()).jailed, true);

  // 4. claude-hook.mjs session-start
  const ccSs = runHookProcess("claude-hook.mjs", ["session-start"], { cwd: repoDir, hook_event_name: "SessionStart" }, testEnv);
  assert.equal(ccSs.hookSpecificOutput?.hookEventName, "SessionStart");
  assert.match(ccSs.hookSpecificOutput?.additionalContext || "", /Repo initialized/);

  // 5. claude-hook.mjs subagent-start (inferred from work/)
  const ccSub = runHookProcess("claude-hook.mjs", ["subagent-start"], { cwd: smokeWork, hook_event_name: "SubagentStart" }, testEnv);
  assert.equal(ccSub.hookSpecificOutput?.hookEventName, "SubagentStart");
  assert.match(ccSub.hookSpecificOutput?.additionalContext || "", /ws_smoke/);

  // 6. claude-hook.mjs pre-tool-use (workspace host-write deny)
  const ccPre = runHookProcess("claude-hook.mjs", ["pre-tool-use"], { cwd: smokeWork, tool_name: "Write", tool_input: { file_path: path.join(repoDir, "hello.txt") } }, testEnv);
  assert.equal(ccPre.hookSpecificOutput?.permissionDecision, "deny");
  assert.ok(ccPre.hookSpecificOutput?.permissionDecisionReason?.includes(path.join(smokeWork, "hello.txt")));
  fs.rmSync(path.join(repoDir, ".metafs", "nodes", "ws_smoke"), { recursive: true, force: true });
  console.log("PASS 3/5: 6 real hook subprocess smoke checks (incl. 1-spawn idle SessionStart proof)");
}

async function testMcpServerAndStudio(repoDir, testEnv, gitEnv) {
  const client = new McpClient(testEnv);
  const callJson = async (name, args) => JSON.parse((await client.callTool(name, args)).result.content[0].text);
  try {
    const init = await client.request("initialize", { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "test", version: "1.0.0" } });
    assert.equal(init.result.protocolVersion, "2025-03-26");
    assert.equal(init.result.serverInfo.name, "metafs-core");
    assert.ok(init.result.capabilities?.tools && init.result.capabilities?.resources);
    client.notify("notifications/initialized", {});
    assert.deepEqual((await client.request("ping", {})).result, {});

    const multilineScope = "- src/parser.zig\n\t- src/ast.zig", multilineDone = "1. zig build test\n\t2. Verify clean diff";
    const [listed, resListMsg, resReadMsg, ov1, dryData, swarmData] = await Promise.all([
      client.request("tools/list", {}),
      client.request("resources/list", {}),
      client.request("resources/read", { uri: "ui://metafs/studio.html" }),
      callJson("metafs_overview", { cwd: repoDir }),
      callJson("metafs_prepare_worker", { cwd: repoDir, name: "w-parser", owner_scope: multilineScope, done_criteria: multilineDone, dry_run: true }),
      callJson("metafs_prepare_worker", { cwd: repoDir, name: "w-swarm", owner_scope: "s", done_criteria: "d", mode: "swarm", dry_run: true }),
    ]);

    const toolsByName = new Map(listed.result.tools.map((t) => [t.name, t]));
    assert.deepEqual([...toolsByName.keys()].sort(), ["app_studio_action", "app_studio_diff", "app_studio_state", "metafs_overview", "metafs_prepare_worker", "metafs_studio"]);
    const modelVisible = listed.result.tools.filter((t) => !Array.isArray(t._meta?.ui?.visibility) || t._meta.ui.visibility.includes("model")).map((t) => t.name).sort();
    assert.deepEqual(modelVisible, ["metafs_overview", "metafs_prepare_worker", "metafs_studio"]);
    assert.equal(toolsByName.get("metafs_studio")._meta?.ui?.resourceUri, "ui://metafs/studio.html");
    const entrypoints = new Set((toolsByName.get("metafs_studio")._meta?.["com.google.antigravity/ui"]?.entrypoints || []).map((e) => e.type));
    assert.ok(entrypoints.has("aux_pane") && entrypoints.has("global"));
    for (const appTool of ["app_studio_state", "app_studio_diff", "app_studio_action"]) {
      const vis = toolsByName.get(appTool)._meta?.ui?.visibility;
      assert.ok(Array.isArray(vis) && vis.includes("app") && !vis.includes("model"));
    }

    const studioRes = (resListMsg.result?.resources || []).find((r) => r.uri === "ui://metafs/studio.html");
    assert.equal(studioRes?.mimeType, "text/html;profile=mcp-app");
    assert.equal(studioRes?._meta?.ui?.prefersBorder, false);

    const studioHtml = resReadMsg.result.contents[0];
    assert.equal(studioHtml.mimeType, "text/html;profile=mcp-app");
    const htmlBytes = Buffer.byteLength(studioHtml.text, "utf8");
    assert.ok(htmlBytes > 0 && htmlBytes < 10 * 1024 * 1024);
    assert.equal(studioHtml.text.match(/<(?:script|link)\b[^>]*https?:\/\//i), null);

    assert.equal(ov1.ok, true);
    assert.equal(ov1.summary.workspace_count, 0);
    assert.equal(ov1.summary.active_locks_count, 0);
    assert.ok(Array.isArray(ov1.leases?.resource_locks));
    assert.equal(dryData.dry_run, true);
    assert.ok(Object.prototype.hasOwnProperty.call(dryData, "warm_cache"));
    assert.match(dryData.worker_brief.split("\n")[0], /^\[metafs-jail v1 ws=w-parser node=.* shim=readonly host=\S+ work=\S+\]$/);
    assert.ok(swarmData.worker_brief.includes("@coordinator [done]"));

    const realData = await callJson("metafs_prepare_worker", { cwd: repoDir, name: "w-parser", owner_scope: multilineScope, done_criteria: multilineDone, git_shim: "readonly" });
    assert.equal(realData.ok, true);
    assert.ok(fs.existsSync(realData.work_path));
    assert.equal(
      realData.worker_brief.split("\n")[0],
      `[metafs-jail v1 ws=w-parser node=${realData.node_id || ""} shim=readonly host=${encodeURIComponent(repoDir)} work=${encodeURIComponent(realData.work_path)}]`
    );
    assert.ok(realData.worker_brief.includes(multilineScope) && realData.worker_brief.includes("Reply directly to the caller"));

    fs.writeFileSync(path.join(realData.work_path, "hello.txt"), "v1\nv2-studio-diff\n");
    const [studioMsg, diffMsg, badAction, snapDry, docDry, rmDry] = await Promise.all([
      client.callTool("metafs_studio", { cwd: repoDir, include_deleted: true }),
      client.callTool("app_studio_diff", { cwd: repoDir, from: "w-parser@base", to: "w-parser" }),
      client.callTool("app_studio_action", { cwd: repoDir, action: "bogus" }),
      client.callTool("app_studio_action", { cwd: repoDir, action: "snap", ws: "w-parser", message: "studio snap", dry_run: true }),
      client.callTool("app_studio_action", { cwd: repoDir, action: "doctor", dry_run: true }),
      client.callTool("app_studio_action", { cwd: repoDir, action: "rm", ws: "w-parser", discard_unexported: true, dry_run: true }),
    ]);
    const state1 = studioMsg.result.structuredContent;
    assert.equal(state1?.summary?.workspace_count, 1);
    assert.equal(state1.workspaces[0].name, "w-parser");
    assert.ok(Array.isArray(state1.deleted) && Array.isArray(state1.pins) && Array.isArray(state1.ops));
    assert.ok(diffMsg.result.structuredContent?.ok && diffMsg.result.structuredContent.files_changed >= 1 && diffMsg.result.structuredContent.patch.includes("v2-studio-diff"));
    assert.equal(badAction.result.isError, true);
    assert.equal(badAction.result.structuredContent?.error?.code, "INVALID_ARGS");
    for (const [lbl, r] of [["snap dry", snapDry], ["doctor dry", docDry], ["rm dry", rmDry]]) {
      assert.equal(r.result.isError, false, `${lbl} failed`);
      assert.equal(r.result.structuredContent?.dry_run, true);
    }

    for (const [label, actionArgs, expectDry] of [
      ["snap real", { action: "snap", ws: "w-parser", message: "studio snap", dry_run: false }, false],
      ["pin dry", { action: "pin", target: "w-parser@tip", pin_name: "studio-pin", dry_run: true }, true],
      ["pin real", { action: "pin", target: "w-parser@tip", pin_name: "studio-pin", dry_run: false }, false],
      ["unpin real", { action: "unpin", pin_name: "studio-pin", dry_run: false }, false],
      ["rm real", { action: "rm", ws: "w-parser", discard_unexported: true, dry_run: false }, false],
    ]) {
      const res = await client.callTool("app_studio_action", { cwd: repoDir, ...actionArgs });
      assert.equal(res.result.isError, false, `app_studio_action failed (${label}): ${JSON.stringify(res.result)}`);
      assert.equal(res.result.structuredContent?.dry_run, expectDry);
    }

    const afterRm = (await client.callTool("app_studio_state", { cwd: repoDir, include_deleted: true })).result.structuredContent;
    assert.equal(afterRm.summary.workspace_count, 0);
    assert.ok(afterRm.deleted?.some((d) => d.name === "w-parser"));

    // Active Markov push end-to-end (`--git-shim=readonly`) across `metafs_prepare_worker`, `SessionStart`, `SubagentStart`, Claude `PreToolUse`, and AGY `pre-tool-use.mjs` stdout purity.
    execFileSync(
      "sh",
      [
        "-c",
        '"$METAFS_BIN" create w-traj --json >/dev/null && "$METAFS_BIN" exec w-traj --git-shim=readonly -- sh -c "true" && "$METAFS_BIN" snap w-traj -m "verified-base" --json >/dev/null && ("$METAFS_BIN" exec w-traj --git-shim=readonly -- sh -c "exit 9" || true) && ("$METAFS_BIN" exec w-traj --git-shim=readonly -- sh -c "exit 9" || true)',
      ],
      { cwd: repoDir, env: cleanHostEnv(testEnv), stdio: "pipe" }
    );
    const childTraj = await callJson("metafs_prepare_worker", {
      cwd: repoDir,
      name: "w-child-traj",
      from: "w-traj",
      owner_scope: "src/",
      done_criteria: "done",
    });
    assert.equal(childTraj.ok, true);
    assert.ok(childTraj.trajectory && Object.hasOwn(childTraj.trajectory, "seeds_digest"));
    assert.equal(childTraj.trajectory.git_shim, "readonly");
    assert.equal(childTraj.trajectory.verified, true);
    assert.ok(childTraj.trajectory.seeds_digest === null || /^[0-9a-f]{64}$/.test(childTraj.trajectory.seeds_digest));
    assert.ok(Array.isArray(childTraj.trajectory?.verified_commands) && childTraj.trajectory.verified_commands.includes("sh -c true"));
    assert.ok(
      childTraj.worker_brief.includes("- Verified at birth (state=`") &&
      childTraj.worker_brief.includes("shim=`readonly`") &&
      childTraj.worker_brief.includes("`sh -c true` — skip ONLY exact matching command(s) while workspace files, local seeds, `--git-shim`, and OS env/toolchain remain unchanged") &&
      childTraj.worker_brief.includes("seeds=`")
    );

    const childOff = await callJson("metafs_prepare_worker", {
      cwd: repoDir,
      name: "w-child-off",
      from: "w-traj",
      git_shim: "off",
      owner_scope: "src/",
      done_criteria: "done",
    });
    assert.equal(childOff.ok, true);
    assert.equal(childOff.trajectory?.git_shim, "off");
    assert.equal(childOff.trajectory?.verified, false);
    assert.deepEqual(childOff.trajectory?.verified_commands, []);

    const trajSt = JSON.parse(execFileSync(testEnv.METAFS_BIN, ["status", "w-traj", "--json"], { cwd: repoDir, env: cleanHostEnv(testEnv), encoding: "utf8" }));
    assert.equal(trajSt.data.here.git_shim, "off");
    assert.equal(trajSt.data.here.verified, false);
    assert.ok(trajSt.warnings.some((w) => w.startsWith("SHIM_SCOPED_VERIFICATION:")));
    const trajStRo = JSON.parse(execFileSync(testEnv.METAFS_BIN, ["status", "w-traj", "--git-shim=readonly", "--json"], { cwd: repoDir, env: cleanHostEnv(testEnv), encoding: "utf8" }));
    assert.equal(trajStRo.data.here.git_shim, "readonly");
    assert.equal(trajStRo.data.here.verified, true);
    const trajNodeId = trajSt.data.node_id, trajWorkPath = trajSt.data.work_path;
    withTestEnv({ ...testEnv, METAFS_NODE_ID: trajNodeId, METAFS_WORK_DIR: trajWorkPath }, () => {
      const ss = buildSessionContext(trajWorkPath, { harness: "claude" }) || "";
      assert.ok(
        ss.includes("[metafs] Verified at state_digest=") &&
        ss.includes("seeds_digest=") &&
        ss.includes("skip ONLY exact matching command(s) while workspace files, local seeds, `--git-shim`, and OS env/toolchain remain unchanged") &&
        ss.includes("already failed at unchanged digest — mutate files/flags before retrying")
      );
    });
    withTestEnv(testEnv, () => {
      const sub = buildSubagentContext(trajWorkPath) || "";
      assert.ok(
        sub.includes("[metafs] Verified at state_digest=") &&
        sub.includes("seeds_digest=") &&
        sub.includes("skip ONLY exact matching command(s) while workspace files, local seeds, `--git-shim`, and OS env/toolchain remain unchanged") &&
        sub.includes("already failed at unchanged digest — mutate files/flags before retrying")
      );
      const advHost = evaluatePreToolUse({ harness: "claude", cwd: repoDir, toolName: "Bash", args: { command: 'metafs exec w-traj --git-shim=readonly -- sh -c "exit 9"' } });
      assert.equal(advHost.decision, "allow");
      assert.match(advHost.advisory || "", /^\[metafs\] ZERO_PROGRESS_RETRY WARNING:.*sh -c exit 9.*2x/);
      const noCrossShimAdv = evaluatePreToolUse({ harness: "claude", cwd: repoDir, toolName: "Bash", args: { command: 'metafs exec w-traj --git-shim=off -- sh -c "exit 9"' } });
      assert.equal(noCrossShimAdv.advisory, undefined);
      const advWs = evaluatePreToolUse({ harness: "claude", cwd: trajWorkPath, toolName: "Bash", args: { command: "exit 9" } });
      assert.equal(advWs.decision, "allow");
      assert.match(advWs.advisory || "", /^\[metafs\] ZERO_PROGRESS_RETRY WARNING:/);
      const noAdv = evaluatePreToolUse({ harness: "claude", cwd: repoDir, toolName: "Bash", args: { command: 'metafs exec w-traj --no-slot --git-shim=readonly -- sh -c "exit 9"' } });
      assert.equal(noAdv.advisory, undefined);
    });

    // Subprocess verification: Claude PreToolUse emits `additionalContext` while AGY `pre-tool-use.mjs` strips `advisory`!
    const ccAdvOut = JSON.parse(
      execFileSync(process.execPath, [path.join(PLUGIN_DIR, "scripts", "claude-hook.mjs"), "pre-tool-use"], {
        cwd: PLUGIN_DIR,
        input: JSON.stringify({ cwd: repoDir, hook_event_name: "PreToolUse", tool_name: "Bash", tool_input: { command: 'metafs exec w-traj --git-shim=readonly -- sh -c "exit 9"' } }),
        encoding: "utf8",
        env: cleanHostEnv(testEnv),
      }).trim()
    );
    assert.equal(ccAdvOut.hookSpecificOutput?.permissionDecision, "allow");
    assert.match(ccAdvOut.hookSpecificOutput?.additionalContext || "", /^\[metafs\] ZERO_PROGRESS_RETRY WARNING:/);

    const agyAdvOut = JSON.parse(
      execFileSync(process.execPath, [path.join(PLUGIN_DIR, "scripts", "pre-tool-use.mjs")], {
        cwd: PLUGIN_DIR,
        input: JSON.stringify({ cwd: repoDir, toolCall: { name: "run_command", args: { CommandLine: 'metafs exec w-traj --git-shim=readonly -- sh -c "exit 9"' } } }),
        encoding: "utf8",
        env: cleanHostEnv(testEnv),
      }).trim()
    );
    assert.deepEqual(agyAdvOut, { decision: "allow" });

    for (const wsCleanup of ["w-child-off", "w-child-traj", "w-traj"]) {
      const rmRes = await client.callTool("app_studio_action", { cwd: repoDir, action: "rm", ws: wsCleanup, discard_unexported: true, dry_run: false });
      assert.equal(rmRes.result.isError, false);
    }

    const refsOut = runSubprocess("git", ["for-each-ref", "refs/metafs"], { cwd: repoDir, env: gitEnv, encoding: "utf8" });
    assert.equal(refsOut.trim(), "", "Expected 0 refs/metafs after rm");
    console.log(`PASS 4/5: MCP stdio JSON-RPC, overview, prepare_worker, Studio UI (${htmlBytes}B), diff & actions`);
  } finally {
    client.close();
  }
}

function testInstallScript(tmpRoot) {
  const installShPath = path.join(REPO_ROOT, "install.sh");
  const instTarget =
    process.platform === "darwin" && process.arch === "arm64" ? "aarch64-macos"
      : process.platform === "linux" && process.arch === "x64" ? "x86_64-linux-musl"
        : process.platform === "linux" && process.arch === "arm64" ? "aarch64-linux-musl" : null;
  assert.ok(instTarget, `unsupported test platform: ${process.platform}/${process.arch}`);

  const instTmp = path.join(tmpRoot, "install-test"), r2Dir = path.join(instTmp, "r2"), stagePkgRoot = path.join(instTmp, "stage");
  const pkgName = `metafs-9.9.9-${instTarget}`, pkgDir = path.join(stagePkgRoot, pkgName);
  for (const d of [
    path.join(r2Dir, "latest"), path.join(r2Dir, "v9.9.9"),
    path.join(pkgDir, "skills", "metafs"), path.join(pkgDir, "plugins", "metafs"),
    path.join(pkgDir, ".claude-plugin"), path.join(pkgDir, ".agents", "plugins"),
  ]) fs.mkdirSync(d, { recursive: true });

  fs.writeFileSync(path.join(pkgDir, "metafs"), "#!/bin/sh\necho 'metafs 9.9.9 (test)'\n", { mode: 0o755 });
  fs.writeFileSync(path.join(pkgDir, "skills", "metafs", "SKILL.md"), "---\nname: metafs\n---\n");
  fs.writeFileSync(path.join(pkgDir, "plugins", "metafs", "plugin.json"), '{"name":"metafs","version":"9.9.9"}\n');
  fs.writeFileSync(path.join(pkgDir, ".claude-plugin", "marketplace.json"), '{"name":"metafs","plugins":[]}\n');
  fs.writeFileSync(path.join(pkgDir, ".agents", "plugins", "marketplace.json"), '{"name":"metafs","plugins":[]}\n');

  const installPluginShPath = path.join(REPO_ROOT, "scripts", "install_plugin.sh");
  const devHomeAgents = path.join(instTmp, "dev-home-agents"), devHomePlain = path.join(instTmp, "dev-home-plain");
  fs.mkdirSync(path.join(devHomeAgents, ".agents", "skills", "metafs"), { recursive: true });
  fs.writeFileSync(path.join(devHomeAgents, ".agents", "skills", "metafs", "SKILL.md"), "stale-skill\n");
  fs.mkdirSync(devHomePlain, { recursive: true });

  const archiveName = `${pkgName}.tar.gz`, archivePath = path.join(r2Dir, "v9.9.9", archiveName);
  runSubprocess(
    "sh",
    [
      "-c",
      'sh -n "$1" && bash -n "$5" "$6" && tar -C "$2" -czf "$3" "$4" && ' +
        'HOME="$7" METAFS_PLUGIN_DIR="$7/plugin" bash "$5" --skip-build >/dev/null && ' +
        'HOME="$8" METAFS_PLUGIN_DIR="$8/plugin" bash "$5" --skip-build >/dev/null && ' +
        'HOME="$8" METAFS_PLUGIN_DIR="$8/plugin2" METAFS_SKILL_DIR="$8/custom-skill" bash "$5" --skip-build >/dev/null',
      "--",
      installShPath,
      stagePkgRoot,
      archivePath,
      pkgName,
      installPluginShPath,
      path.join(REPO_ROOT, "scripts", "build_release.sh"),
      devHomeAgents,
      devHomePlain,
    ],
    { env: cleanHostEnv(), stdio: "pipe" }
  );
  const expectedStandaloneSkill = fs.readFileSync(path.join(REPO_ROOT, "skills", "metafs", "SKILL.md"), "utf8");
  assert.equal(fs.readFileSync(path.join(devHomeAgents, ".agents", "skills", "metafs", "SKILL.md"), "utf8"), expectedStandaloneSkill);
  assert.ok(fs.existsSync(path.join(devHomeAgents, "plugin", "dist", "studio.html")));
  assert.equal(fs.existsSync(path.join(devHomeAgents, "plugin", "scripts", "test_plugin.mjs")), false);
  assert.equal(fs.existsSync(path.join(devHomePlain, ".agents")), false);
  assert.equal(fs.readFileSync(path.join(devHomePlain, "custom-skill", "SKILL.md"), "utf8"), expectedStandaloneSkill);
  const digest = crypto.createHash("sha256").update(fs.readFileSync(archivePath)).digest("hex");
  fs.writeFileSync(path.join(r2Dir, "v9.9.9", "SHA256SUMS.txt"), `${digest}  ${archiveName}\n`);
  fs.writeFileSync(path.join(r2Dir, "latest", "VERSION"), "9.9.9\n");

  const stubBin = path.join(instTmp, "bin"), stubLog = path.join(instTmp, "stub.log");
  fs.mkdirSync(stubBin, { recursive: true });
  for (const tool of ["claude", "codex"]) {
    fs.writeFileSync(path.join(stubBin, tool), `#!/bin/sh\nprintf '${tool} %s\\n' "$*" >> "${stubLog}"\nexit 0\n`, { mode: 0o755 });
  }

  const isoHome = path.join(instTmp, "home");
  fs.mkdirSync(path.join(isoHome, ".gemini"), { recursive: true });
  const instEnv = cleanHostEnv({ HOME: isoHome, PATH: `${stubBin}:${ORIG_ENV.PATH || "/usr/bin:/bin"}`, METAFS_BASE_URL: `file://${r2Dir}` });
  runSubprocess("sh", [installShPath, "--auto"], { env: instEnv, stdio: "pipe" });

  const mpDir = path.join(isoHome, ".local", "share", "metafs", "marketplace");
  assert.ok(fs.existsSync(path.join(isoHome, ".local", "bin", "metafs")));
  assert.ok(fs.existsSync(path.join(isoHome, ".agents", "skills", "metafs", "SKILL.md")));
  assert.ok(fs.existsSync(path.join(isoHome, ".gemini", "config", "plugins", "metafs", "plugin.json")));
  assert.equal(fs.existsSync(path.join(isoHome, ".metafs")), false);
  assert.deepEqual(fs.readFileSync(stubLog, "utf8").trim().split("\n"), [
    `claude plugin marketplace add ${mpDir}`,
    "claude plugin marketplace update metafs",
    "claude plugin install metafs@metafs",
    "claude plugin update metafs@metafs",
    `codex plugin marketplace add ${mpDir}`,
    "codex plugin add metafs@metafs",
  ]);

  runSubprocess("sh", [installShPath, "--uninstall"], { env: instEnv, stdio: "pipe" });
  for (const rel of [[".local", "bin", "metafs"], [".local", "share", "metafs"], [".agents", "skills", "metafs"], [".gemini", "config", "plugins", "metafs"]]) {
    assert.equal(fs.existsSync(path.join(isoHome, ...rel)), false, `uninstall left ${rel.join("/")}`);
  }
  console.log(`PASS 5/5: install.sh POSIX syntax and auto-install/upgrade/uninstall contract (${subprocessSpawns} total spawns)`);
}

async function main() {
  testBundleAndStudioParity();

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "metafs-plugin-test-"));
  try {
    const repoDir = path.join(tmpRoot, "repo"), metafsHome = path.join(tmpRoot, "metafs_home");
    fs.mkdirSync(repoDir, { recursive: true });
    fs.mkdirSync(metafsHome, { recursive: true });

    const metafsBin = ORIG_ENV.METAFS_BIN || withTestEnv({}, () => resolveMetafsBin()) || path.join(os.homedir(), ".local", "bin", "metafs");
    assert.ok(metafsBin && fs.existsSync(metafsBin), `metafs binary missing at ${metafsBin}`);

    const gitEnv = cleanHostEnv({
      METAFS_HOME: metafsHome,
      GIT_AUTHOR_NAME: "Test",
      GIT_AUTHOR_EMAIL: "test@localhost",
      GIT_COMMITTER_NAME: "Test",
      GIT_COMMITTER_EMAIL: "test@localhost",
    });
    fs.writeFileSync(path.join(repoDir, "hello.txt"), "v1\n");
    runSubprocess("sh", ["-c", "git init -b main && git add hello.txt && git commit -m init"], { cwd: repoDir, env: gitEnv, stdio: "pipe" });
    runSubprocess(metafsBin, ["sys", "init", "--json"], { cwd: repoDir, env: gitEnv, stdio: "pipe" });

    const testEnv = { METAFS_HOME: metafsHome, METAFS_BIN: metafsBin };
    testInProcessUnifiedGuardrails(tmpRoot, metafsBin);
    testHookSubprocessSmokes(tmpRoot, repoDir, testEnv);
    await testMcpServerAndStudio(repoDir, testEnv, gitEnv);
    testInstallScript(tmpRoot);
    assert.ok(subprocessSpawns < 15, `expected < 15 direct subprocess spawns, got ${subprocessSpawns}`);
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error("PLUGIN TEST FAILED:", err);
  process.exit(1);
});
