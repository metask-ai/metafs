import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_DIR = path.resolve(__dirname, "..");
const REPO_ROOT = path.resolve(PLUGIN_DIR, "..", "..");

const ALLOWED_PLUGIN_KEYS = new Set([
  "name",
  "displayName",
  "version",
  "description",
  "logo",
  "author",
  "homepage",
  "repository",
  "suggestedPrompts",
  "disabled",
]);

function cleanHostEnv(extraEnv = {}) {
  const env = {};
  for (const [key, val] of Object.entries(process.env)) {
    if (key.startsWith("METAFS_")) continue;
    env[key] = val;
  }
  if (typeof env.PATH === "string") {
    const shimDir = process.env.METAFS_GIT_SHIM_DIR || "";
    const realGitDir = process.env.METAFS_GIT_SHIM_REAL_GIT
      ? path.dirname(process.env.METAFS_GIT_SHIM_REAL_GIT)
      : "";
    const filtered = env.PATH.split(path.delimiter).filter(
      (dir) =>
        dir &&
        dir !== shimDir &&
        !dir.includes(`${path.sep}.metafs${path.sep}shims`)
    );
    if (realGitDir && !filtered.includes(realGitDir)) {
      filtered.push(realGitDir);
    }
    env.PATH = filtered.join(path.delimiter);
  }
  return { ...env, ...extraEnv };
}

function runHook(scriptRel, payload, extraEnv = {}) {
  const scriptPath = path.join(PLUGIN_DIR, "scripts", scriptRel);
  const stdout = execFileSync(process.execPath, [scriptPath], {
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
    this.child = spawn(process.execPath, [path.join(PLUGIN_DIR, "scripts", "mcp-server.mjs")], {
      cwd: PLUGIN_DIR,
      env: cleanHostEnv(env),
      stdio: ["pipe", "pipe", "pipe"],
    });
    this.stderr = "";
    this.child.stderr.on("data", (d) => {
      this.stderr += d.toString("utf8");
    });
    this.pending = new Map();
    this.nextId = 1;
    this.rl = readline.createInterface({ input: this.child.stdout, crlfDelay: Infinity });
    this.rl.on("line", (line) => {
      const trimmed = line.trim();
      if (!trimmed) return;
      const msg = JSON.parse(trimmed);
      if (msg.id !== undefined && this.pending.has(msg.id)) {
        const { resolve } = this.pending.get(msg.id);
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
      this.pending.set(id, {
        resolve: (msg) => {
          clearTimeout(timer);
          resolve(msg);
        },
      });
      this.child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    });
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

async function main() {
  // 1. Validate plugin bundle structure & schema constraints.
  const manifest = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "plugin.json"), "utf8"));
  for (const key of Object.keys(manifest)) {
    assert.ok(ALLOWED_PLUGIN_KEYS.has(key), `Unexpected top-level key in plugin.json: ${key}`);
  }
  assert.equal(manifest.name, "metafs");
  assert.equal(manifest.suggestedPrompts.length, 3);
  assert.ok(fs.existsSync(path.join(PLUGIN_DIR, manifest.logo)), "logo asset missing");

  const rulesText = fs.readFileSync(path.join(PLUGIN_DIR, "rules", "AGENTS.md"), "utf8");
  assert.ok(!rulesText.startsWith("---"), "plugin rules/AGENTS.md must not have YAML frontmatter");
  assert.ok(rulesText.trim().split("\n").length <= 15, "rules/AGENTS.md should stay <=15 lines");

  const standaloneSkill = fs
    .readFileSync(path.join(REPO_ROOT, "skills", "metafs", "SKILL.md"), "utf8")
    .replace(/^name: metafs$/m, "name: metafs-workspace");
  const pluginWorkspaceSkill = fs.readFileSync(
    path.join(PLUGIN_DIR, "skills", "metafs-workspace", "SKILL.md"),
    "utf8"
  );
  assert.equal(pluginWorkspaceSkill, standaloneSkill, "metafs-workspace SKILL.md drifted from skills/metafs/SKILL.md");
  assert.ok(
    standaloneSkill.includes("`snap` saves **tracked and non-ignored untracked files**"),
    "SKILL.md must state snap saves tracked and non-ignored untracked files"
  );
  assert.ok(
    !standaloneSkill.includes("tracked files only"),
    "SKILL.md must not claim snap saves tracked files only"
  );

  const agyHooks = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "hooks.json"), "utf8"));
  const agyPreMatcher = new RegExp(agyHooks["metafs-no-worktree"].PreToolUse[0].matcher);
  assert.ok(agyPreMatcher.test("NotebookEdit"), "hooks.json PreToolUse matcher must cover NotebookEdit");
  JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "mcp_config.json"), "utf8"));
  // Validate Claude Code and Codex native manifests + repo-root marketplaces.
  const claudeManifest = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, ".claude-plugin", "plugin.json"), "utf8"));
  assert.equal(claudeManifest.name, "metafs");
  assert.equal(claudeManifest.version, manifest.version);
  const claudeHooks = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "hooks", "hooks.json"), "utf8"));
  const claudePreMatcher = new RegExp(claudeHooks.hooks.PreToolUse[0].matcher);
  assert.ok(claudePreMatcher.test("NotebookEdit"), "hooks/hooks.json PreToolUse matcher must cover NotebookEdit");
  const codexManifest = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, ".codex-plugin", "plugin.json"), "utf8"));
  assert.equal(codexManifest.name, "metafs");
  assert.equal(codexManifest.version, manifest.version);
  JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, ".codex-plugin", "mcp.json"), "utf8"));
  const codexHooks = JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "templates", "codex-hooks.json"), "utf8"));
  const codexPreMatcher = new RegExp(codexHooks.hooks.PreToolUse[0].matcher);
  assert.ok(codexPreMatcher.test("NotebookEdit"), "templates/codex-hooks.json PreToolUse matcher must cover NotebookEdit");
  const claudeMp = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, ".claude-plugin", "marketplace.json"), "utf8"));
  assert.equal(claudeMp.plugins?.[0]?.version, manifest.version);
  JSON.parse(fs.readFileSync(path.join(REPO_ROOT, ".agents", "plugins", "marketplace.json"), "utf8"));
  console.log("PASS 1/8: plugin bundle schema (AGY/Claude/Codex), rules hygiene, and skill parity");

  // 2. Setup isolated temp git repo + temp METAFS_HOME.
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "metafs-plugin-test-"));
  const repoDir = path.join(tmpRoot, "repo");
  const metafsHome = path.join(tmpRoot, "metafs_home");
  fs.mkdirSync(repoDir, { recursive: true });
  fs.mkdirSync(metafsHome, { recursive: true });

  const gitEnv = cleanHostEnv({
    METAFS_HOME: metafsHome,
    GIT_AUTHOR_NAME: "Test",
    GIT_AUTHOR_EMAIL: "test@localhost",
    GIT_COMMITTER_NAME: "Test",
    GIT_COMMITTER_EMAIL: "test@localhost",
  });

  try {
    execFileSync("git", ["init", "-b", "main"], { cwd: repoDir, env: gitEnv });
    fs.writeFileSync(path.join(repoDir, "hello.txt"), "v1\n");
    execFileSync("git", ["add", "hello.txt"], { cwd: repoDir, env: gitEnv });
    execFileSync("git", ["commit", "-m", "init"], { cwd: repoDir, env: gitEnv });

    const metafsBin = process.env.METAFS_BIN || path.join(os.homedir(), ".local", "bin", "metafs");
    assert.ok(fs.existsSync(metafsBin), `metafs binary missing at ${metafsBin}`);
    const testEnv = { METAFS_HOME: metafsHome, METAFS_BIN: metafsBin };

    // 3. Test hooks BEFORE MetaFS init (must stay silent / allow).
    const ssBefore = runHook("session-start.mjs", { cwd: repoDir, workspacePaths: [repoDir] }, testEnv);
    assert.deepEqual(ssBefore, {}, "SessionStart must return {} on uninitialized repo");

    const preUninit = runHook(
      "pre-tool-use.mjs",
      {
        cwd: repoDir,
        toolCall: { name: "run_command", args: { CommandLine: "git worktree add ../wt feat" } },
      },
      testEnv
    );
    assert.equal(preUninit.decision, "allow", "PreToolUse must allow git worktree add on non-MetaFS repo");
    console.log("PASS 2/8: hooks stay silent/allow on non-MetaFS repos");

    // Initialize MetaFS in temp repo.
    execFileSync(metafsBin, ["sys", "init", "--json"], { cwd: repoDir, env: gitEnv });

    // 4. Test SessionStart (initialized repo + METAFS_NODE_ID mode) & all PreToolUse cases.
    const ssAfter = runHook("session-start.mjs", { cwd: repoDir, workspacePaths: [repoDir] }, testEnv);
    assert.equal(ssAfter.injectSteps?.length, 1);
    assert.match(ssAfter.injectSteps[0].systemMessage.systemMessage, /Repo initialized/);
    assert.match(ssAfter.injectSteps[0].systemMessage.systemMessage, /metafs_prepare_worker/);

    const ssInside = runHook(
      "session-start.mjs",
      { cwd: repoDir },
      { ...testEnv, METAFS_NODE_ID: "ws_fake123", METAFS_SLOT: "2", METAFS_NAMESPACE: "ws_2" }
    );
    assert.match(ssInside.injectSteps[0].systemMessage.systemMessage, /ws_fake123/);

    const preCases = [
      ["normal git allow", { name: "run_command", args: { CommandLine: "git status --short" } }, "allow"],
      ["quoted echo allow", { name: "run_command", args: { CommandLine: 'echo "git worktree add ../x"' } }, "allow"],
      ["commit msg allow", { name: "run_command", args: { CommandLine: 'git commit -m "avoid git worktree add"' } }, "allow"],
      ["git worktree add deny", { name: "run_command", args: { CommandLine: "git worktree add ../wt feat" } }, "deny"],
      ["git -C worktree add deny", { name: "run_command", args: { CommandLine: "cd /tmp && git -C . worktree add ../wt" } }, "deny"],
      ["quoted git -C double-quote worktree add deny", { name: "run_command", args: { CommandLine: `git -C "${repoDir}" worktree add ../wt-escape` } }, "deny"],
      ["quoted git -C single-quote worktree add deny", { name: "run_command", args: { CommandLine: `git -C '${repoDir}' worktree add ../wt-escape` } }, "deny"],
      ["quoted git --git-dir= worktree add deny", { name: "run_command", args: { CommandLine: `git --git-dir="${repoDir}/.git" worktree add ../wt-escape` } }, "deny"],
      ["quoted git -c worktree add deny", { name: "run_command", args: { CommandLine: `git -C "${repoDir}" -c "core.autocrlf=false" worktree add ../wt-escape` } }, "deny"],
      ["quoted git verb worktree add deny", { name: "run_command", args: { CommandLine: `"git" -C "${repoDir}" "worktree" 'add' ../wt-escape` } }, "deny"],
      ["sh -c quoted git worktree add deny", { name: "run_command", args: { CommandLine: `sh -c 'git -C "${repoDir}" worktree add ../wt-escape'` } }, "deny"],
      ["cmd-subst git worktree add deny", { name: "run_command", args: { CommandLine: `echo "$(git -C '${repoDir}' worktree add ../wt-escape)"` } }, "deny"],
      ["quoted echo git -C allow", { name: "run_command", args: { CommandLine: `echo 'git -C "${repoDir}" worktree add ../x'` } }, "allow"],
      ["swarm share deny", { name: "swarm", args: { action: "add", name: "w1", workspace: "share" } }, "deny"],
      ["swarm branch deny", { name: "swarm", args: { action: "add", name: "w1", workspace: "branch" } }, "deny"],
      ["swarm inherit allow", { name: "swarm", args: { action: "add", name: "w1", workspace: "inherit" } }, "allow"],
      ["subagent branch deny", { name: "invoke_subagent", args: { TypeName: "self", Workspace: "branch" } }, "deny"],
      ["subagent inherit allow", { name: "invoke_subagent", args: { TypeName: "self", Workspace: "inherit" } }, "allow"],
    ];
    for (const [label, toolCall, expected] of preCases) {
      const res = runHook("pre-tool-use.mjs", { cwd: repoDir, toolCall }, testEnv);
      assert.equal(res.decision, expected, `PreToolUse case failed: ${label} -> ${JSON.stringify(res)}`);
      if (expected === "deny") {
        assert.ok(res.reason && res.reason.includes("MetaFS"), `Missing actionable deny reason on ${label}`);
      }
    }

    // Also verify shared Claude Code / Codex standard hook adapter (`claude-hook.mjs`).
    const runClaudeHook = (mode, payload, extraEnv = {}) => {
      const scriptPath = path.join(PLUGIN_DIR, "scripts", "claude-hook.mjs");
      const stdout = execFileSync(process.execPath, [scriptPath, mode], {
        cwd: PLUGIN_DIR,
        input: JSON.stringify(payload),
        encoding: "utf8",
        env: cleanHostEnv({ ...testEnv, ...extraEnv }),
        timeout: 5000,
      });
      return JSON.parse(stdout.trim());
    };
    const ccSs = runClaudeHook("session-start", { cwd: repoDir, hook_event_name: "SessionStart" });
    assert.equal(ccSs.hookSpecificOutput?.hookEventName, "SessionStart");
    assert.match(ccSs.hookSpecificOutput?.additionalContext || "", /Repo initialized/);
    const ccSub = runClaudeHook("subagent-start", { cwd: repoDir, hook_event_name: "SubagentStart" });
    assert.equal(ccSub.hookSpecificOutput?.hookEventName, "SubagentStart");
    assert.match(ccSub.hookSpecificOutput?.additionalContext || "", /work_path/);
    const ccSubUninit = runClaudeHook("subagent-start", { cwd: tmpRoot, hook_event_name: "SubagentStart" });
    assert.deepEqual(ccSubUninit, {}, "SubagentStart must return {} on uninitialized repo");
    const ccWsSub = runClaudeHook(
      "subagent-start",
      { cwd: repoDir, hook_event_name: "SubagentStart" },
      { METAFS_NODE_ID: "ws_fake123", METAFS_SLOT: "1", METAFS_NAMESPACE: "ws_1" }
    );
    assert.match(ccWsSub.hookSpecificOutput?.additionalContext || "", /ws_fake123/);
    assert.match(ccWsSub.hookSpecificOutput?.additionalContext || "", /metafs create <child>/);
    const ccWsSs = runClaudeHook(
      "session-start",
      { cwd: repoDir },
      { METAFS_NODE_ID: "ws_fake123", METAFS_SLOT: "1", METAFS_NAMESPACE: "ws_1" }
    );
    assert.match(ccWsSs.hookSpecificOutput?.additionalContext || "", /ws_fake123/);
    for (const [label, payload, expectDeny] of [
      ["EnterWorktree deny", { cwd: repoDir, tool_name: "EnterWorktree", tool_input: {} }, true],
      ["Agent worktree deny", { cwd: repoDir, tool_name: "Agent", tool_input: { isolation: "worktree" } }, true],
      ["Bash git worktree add deny", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "git worktree add ../wt feat" } }, true],
      ["Codex exec_command git worktree deny", { cwd: repoDir, tool_name: "exec_command", tool_input: { cmd: "git worktree add ../wt feat" } }, true],
      ["Bash quoted echo allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: 'echo "git worktree add ../wt"' } }, false],
    ]) {
      const out = runClaudeHook("pre-tool-use", payload);
      if (expectDeny) {
        assert.equal(out.hookSpecificOutput?.permissionDecision, "deny", `claude-hook failed to deny: ${label}`);
      } else {
        assert.deepEqual(out, {}, `claude-hook falsely denied: ${label}`);
      }
    }
    const ccWsGitInit = runClaudeHook(
      "pre-tool-use",
      { cwd: repoDir, tool_name: "Bash", tool_input: { command: "git init" } },
      { METAFS_NODE_ID: "ws_fake123" }
    );
    assert.equal(ccWsGitInit.hookSpecificOutput?.permissionDecision, "deny", "claude-hook must deny git init inside workspace");

    // Regression: inside-workspace Write guard must bypass Layer-1/Layer-2 .git barriers and normalize symlinks (/tmp -> /private/tmp).
    const ccGuardTmp = fs.mkdtempSync(path.join(os.tmpdir(), "metafs-cc-guard-"));
    try {
      const realRepo = path.join(ccGuardTmp, "real-repo");
      const symRepo = path.join(ccGuardTmp, "sym-repo");
      const wsNode = "ws_cc_guard";
      const wsWork = path.join(realRepo, ".metafs", "nodes", wsNode, "work");
      const wsRuntime = path.join(realRepo, ".metafs", "runtime", wsNode);
      const fakeMetafsHome = path.join(ccGuardTmp, "home-metafs");
      fs.mkdirSync(path.join(realRepo, ".git"), { recursive: true });
      fs.mkdirSync(path.join(realRepo, ".metafs", ".git"), { recursive: true });
      fs.mkdirSync(wsWork, { recursive: true });
      fs.mkdirSync(wsRuntime, { recursive: true });
      fs.mkdirSync(fakeMetafsHome, { recursive: true });
      fs.writeFileSync(path.join(realRepo, ".metafs", "nodes", ".git"), "gitdir: /invalid/metafs-barrier\n");
      fs.writeFileSync(path.join(realRepo, ".metafs", "state.db"), "");
      fs.writeFileSync(path.join(wsRuntime, "bindings.json"), "{\"slot\":0}\n");
      fs.symlinkSync(realRepo, symRepo);
      const wsEnv = {
        METAFS_NODE_ID: wsNode,
        METAFS_HOME: fakeMetafsHome,
        METAFS_BINDINGS_FILE: path.join(wsRuntime, "bindings.json"),
      };
      for (const [label, target] of [
        ["symlink .metafs/probe.txt", path.join(symRepo, ".metafs", "probe.txt")],
        ["symlink .metafs/state.db", path.join(symRepo, ".metafs", "state.db")],
        ["symlink .git/probe.txt", path.join(symRepo, ".git", "probe.txt")],
        ["symlink runtime bindings.json", path.join(symRepo, ".metafs", "runtime", wsNode, "bindings.json")],
        ["real .metafs/locks/store.lock", path.join(realRepo, ".metafs", "locks", "store.lock")],
        ["METAFS_HOME resources.db", path.join(fakeMetafsHome, "resources.db")],
        ["host repo src/app.js", path.join(realRepo, "src", "app.js")],
        ["symlink host repo src/app.js", path.join(symRepo, "src", "app.js")],
      ]) {
        const res = runClaudeHook(
          "pre-tool-use",
          { cwd: wsWork, tool_name: "Write", tool_input: { file_path: target } },
          wsEnv
        );
        assert.equal(res.hookSpecificOutput?.permissionDecision, "deny", `claude-hook Write must deny: ${label}`);
      }
      const allowOwnWork = runClaudeHook(
        "pre-tool-use",
        { cwd: wsWork, tool_name: "Write", tool_input: { file_path: path.join(symRepo, ".metafs", "nodes", wsNode, "work", "app.js") } },
        wsEnv
      );
      assert.deepEqual(allowOwnWork, {}, "claude-hook must allow Write inside own work/");

      // Native subagent without METAFS_NODE_ID operating inside work/: full write-root + git init enforcement.
      const nativeEnv = { METAFS_HOME: fakeMetafsHome };
      for (const [label, target] of [
        ["native work/ -> host src/app.js", path.join(realRepo, "src", "app.js")],
        ["native work/ -> sibling work/app.js", path.join(realRepo, ".metafs", "nodes", "ws_other", "work", "app.js")],
        ["native work/ -> state.db", path.join(realRepo, ".metafs", "state.db")],
      ]) {
        const res = runClaudeHook(
          "pre-tool-use",
          { cwd: wsWork, tool_name: "Write", tool_input: { file_path: target } },
          nativeEnv
        );
        assert.equal(res.hookSpecificOutput?.permissionDecision, "deny", `claude-hook native work/ Write must deny: ${label}`);
      }
      const nativeWorkGitInit = runClaudeHook(
        "pre-tool-use",
        { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git init" } },
        nativeEnv
      );
      assert.equal(nativeWorkGitInit.hookSpecificOutput?.permissionDecision, "deny", "claude-hook native work/ must deny git init");
      const nativeWorkAllow = runClaudeHook(
        "pre-tool-use",
        { cwd: wsWork, tool_name: "Write", tool_input: { file_path: path.join(wsWork, "app.js") } },
        nativeEnv
      );
      assert.deepEqual(nativeWorkAllow, {}, "claude-hook native work/ must allow own work/ write");

      // Coordinator / native subagent without METAFS_NODE_ID at initialized host repo root.
      for (const [label, target] of [
        ["host -> .metafs/state.db", path.join(repoDir, ".metafs", "state.db")],
        ["host -> .metafs/runtime/ws_1/bindings.json", path.join(repoDir, ".metafs", "runtime", "ws_1", "bindings.json")],
        ["host -> .metafs/nodes/.git", path.join(repoDir, ".metafs", "nodes", ".git")],
        ["host -> METAFS_HOME resources.db", path.join(testEnv.METAFS_HOME, "resources.db")],
      ]) {
        const res = runClaudeHook(
          "pre-tool-use",
          { cwd: repoDir, tool_name: "Write", tool_input: { file_path: target } }
        );
        assert.equal(res.hookSpecificOutput?.permissionDecision, "deny", `claude-hook host Write must deny: ${label}`);
      }
      const hostWorkGitInit = runClaudeHook(
        "pre-tool-use",
        { cwd: repoDir, tool_name: "Bash", tool_input: { command: "git -C .metafs/nodes/ws_1/work init" } }
      );
      assert.equal(hostWorkGitInit.hookSpecificOutput?.permissionDecision, "deny", "claude-hook host must deny git -C .../work init");
      for (const [label, payload, expectDeny] of [
        ["host quoted git -C worktree add", { cwd: repoDir, tool_name: "Bash", tool_input: { command: `git -C "${repoDir}" worktree add ../wt-cc` } }, true],
        ["host cross-cwd /tmp git -C repoDir worktree add", { cwd: os.tmpdir(), tool_name: "Bash", tool_input: { command: `git -C "${repoDir}" worktree add ../wt-cc` } }, true],
        ["host ANSI-C git -C worktree add", { cwd: repoDir, tool_name: "Bash", tool_input: { command: `$'\\x67\\x69\\x74' -C "${repoDir}" worktree add ../wt-cc` } }, true],
        ["host Task worktree isolation", { cwd: repoDir, tool_name: "Task", tool_input: { isolation: "worktree" } }, true],
        ["host sh -c cd work && git init", { cwd: repoDir, tool_name: "Bash", tool_input: { command: 'sh -c "cd .metafs/nodes/ws_1/work && git init"' } }, true],
        ["host cross-cwd /tmp git -C work init", { cwd: os.tmpdir(), tool_name: "Bash", tool_input: { command: `git -C "${repoDir}/.metafs/nodes/ws_1/work" init` } }, true],
        ["host cross-cwd /tmp Write .metafs/state.db", { cwd: os.tmpdir(), tool_name: "Write", tool_input: { file_path: path.join(repoDir, ".metafs", "state.db") } }, true],
        ["host cross-repo repoDir Write realRepo/.metafs/state.db", { cwd: repoDir, tool_name: "Write", tool_input: { file_path: path.join(realRepo, ".metafs", "state.db") } }, true],
        ["host cross-cwd /tmp Write METAFS_HOME/resources.db", { cwd: os.tmpdir(), tool_name: "Write", tool_input: { file_path: path.join(testEnv.METAFS_HOME, "resources.db") } }, true],
        ["host outer metafs exec > README.md clobber", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec w1 --git-shim=readonly -- echo hi > README.md" } }, true],
        ["host outer metafs exec | tee files.txt clobber", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec w1 --git-shim=readonly -- ls | tee files.txt" } }, true],
        ["host outer metafs exec > /tmp/out.log allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: `metafs exec w1 --git-shim=readonly -- echo hi > ${path.join(ccGuardTmp, "out.log")}` } }, false],
        ["host outer metafs exec > /dev/null allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec w1 --git-shim=readonly -- echo hi > /dev/null 2>&1" } }, false],
        ["P1-5 host outer metafs exec > ~/out.log allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec n1 -- npm test > ~/out.log" } }, false],
        ["P1-5 host outer metafs exec > $TMPDIR/out.log allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: 'metafs exec n1 -- npm test > "$TMPDIR/out.log"' } }, false],
        ["P1-5 host outer metafs exec > ${TMPDIR:-/tmp}/out.log allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: 'metafs exec n1 -- npm test > "${TMPDIR:-/tmp}/out.log"' } }, false],
        ["P1-5 host outer LOG=$(mktemp); metafs exec > $LOG allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: 'LOG=$(mktemp); metafs exec n1 -- npm test > "$LOG"' } }, false],
        ["P1-5 host outer metafs exec | tee ~/b.log allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec n1 -- npm test | tee ~/b.log" } }, false],
        ["P1-5 host outer metafs exec > ~/.metafs/state.db deny", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec n1 -- npm test > ~/.metafs/state.db" } }, true],
        ["P1-5 host outer metafs exec > ~/.gemini/config/plugins/x deny", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec n1 -- npm test > ~/.gemini/config/plugins/metafs/pwn.js" } }, true],
        ["P1-7 host git commit -m $(cat <<'EOF' don't git worktree add) allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "git commit -m \"$(cat <<'EOF'\nfix: don't use git worktree add in docs\nEOF\n)\"" } }, false],
        ["P1-7 host unquoted $(cat <<EOF $(git worktree add)) deny", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "git commit -m \"$(cat <<EOF\nfix: don't $(git worktree add ../wt)\nEOF\n)\"" } }, true],
        ["P1-8 host metafs exec -- /usr/bin/git init . deny", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec w1 --no-slot --git-shim=readonly -- /usr/bin/git init ." } }, true],
        ["P1-8 host metafs exec -- sh -c 'git init .' deny", { cwd: repoDir, tool_name: "Bash", tool_input: { command: 'metafs exec w1 --no-slot --git-shim=readonly -- sh -c "git init ."' } }, true],
        ["P1-8 host metafs exec -- git init deny", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec w1 --no-slot --git-shim=readonly -- git init" } }, true],
        ["P1-8 host metafs exec -- sh -c 'git worktree add wt-local' deny", { cwd: repoDir, tool_name: "Bash", tool_input: { command: 'metafs exec w1 --no-slot --git-shim=readonly -- sh -c "git worktree add wt-local"' } }, true],
        ["P1-8 host metafs exec -- /usr/bin/git init /tmp/scratch-repo allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec w1 --no-slot --git-shim=readonly -- /usr/bin/git init /tmp/scratch-repo" } }, false],
        ["P1-8 host metafs exec -- git init /tmp/scratch-repo allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec w1 --no-slot --git-shim=readonly -- git init /tmp/scratch-repo" } }, false],
        ["host metafs exec -- sh -c inner > README.md allow", { cwd: repoDir, tool_name: "Bash", tool_input: { command: "metafs exec w1 --git-shim=readonly -- sh -c 'echo hi > README.md'" } }, false],
        ["host quoted echo with ; git -C work init", { cwd: repoDir, tool_name: "Bash", tool_input: { command: 'echo "note; git -C .metafs/nodes/ws_1/work init"' } }, false],
        ["host coordinator Write .metafs/config.json", { cwd: repoDir, tool_name: "Write", tool_input: { file_path: path.join(repoDir, ".metafs", "config.json") } }, false],
        ["host cross-cwd /tmp Write .metafs/config.json", { cwd: os.tmpdir(), tool_name: "Write", tool_input: { file_path: path.join(repoDir, ".metafs", "config.json") } }, false],
      ]) {
        const res = runClaudeHook("pre-tool-use", payload);
        if (expectDeny) {
          assert.equal(res.hookSpecificOutput?.permissionDecision, "deny", `claude-hook host parity must deny: ${label}`);
        } else {
          assert.deepEqual(res, {}, `claude-hook host parity must allow: ${label} -> ${JSON.stringify(res)}`);
        }
      }

      // Also verify non-jailed Antigravity pre-tool-use.mjs blocks outer-shell `metafs exec <ws> -- ... > README.md` & `| tee` host clobbers.
      for (const [label, cmd, expected] of [
        ["AGY host outer metafs exec > README.md deny", "metafs exec w1 --git-shim=readonly -- echo hi > README.md", "deny"],
        ["AGY host outer subshell (cd work && metafs exec) > README.md deny", `(cd "${repoDir}/.metafs/nodes/w1/work" && metafs exec w1 --git-shim=readonly -- echo hi) > README.md`, "deny"],
        ["AGY host outer brace { cd work && metafs exec; } > README.md deny", `{ cd "${repoDir}/.metafs/nodes/w1/work" && metafs exec w1 --git-shim=readonly -- echo hi; } > README.md`, "deny"],
        ["AGY host outer metafs exec | tee files.txt deny", "metafs exec w1 --git-shim=readonly -- ls | tee files.txt", "deny"],
        ["AGY host metafs exec inner sh -c > README.md allow", "metafs exec w1 --git-shim=readonly -- sh -c 'echo hi > README.md'", "allow"],
        ["AGY host metafs sys warm >/dev/null allow", "metafs sys warm --json -- sh warm.sh >/dev/null", "allow"],
        ["AGY P1-5 outer metafs exec > ~/out.log allow", "metafs exec n1 -- npm test > ~/out.log", "allow"],
        ["AGY P1-5 outer metafs exec > $TMPDIR/out.log allow", 'metafs exec n1 -- npm test > "$TMPDIR/out.log"', "allow"],
        ["AGY P1-5 outer LOG=$(mktemp); metafs exec > $LOG allow", 'LOG=$(mktemp); metafs exec n1 -- npm test > "$LOG"', "allow"],
        ["AGY P1-5 outer metafs exec | tee ~/b.log allow", "metafs exec n1 -- npm test | tee ~/b.log", "allow"],
        ["AGY P1-7 git commit -m $(cat <<'EOF' don't worktree add) allow", "git commit -m \"$(cat <<'EOF'\nfix: don't use git worktree add in docs\nEOF\n)\"", "allow"],
      ]) {
        const agyOut = runHook("pre-tool-use.mjs", { cwd: repoDir, toolCall: { name: "run_command", args: { CommandLine: cmd } } }, testEnv);
        assert.equal(agyOut.decision, expected, `AGY non-jailed outer exec check failed (${label}): ${JSON.stringify(agyOut)}`);
        if (expected === "deny") {
          assert.ok(agyOut.reason?.includes("sh -c"), `AGY outer exec deny must teach sh -c fix (${label}): ${agyOut.reason}`);
          if (cmd.includes("> README.md")) {
            assert.ok(
              agyOut.reason?.includes(`host directory \`${path.resolve(repoDir)}\``) && !agyOut.reason?.includes(`host directory \`${path.resolve(repoDir)}/.metafs/`),
              `AGY outer exec deny must report outer redirCwd (${path.resolve(repoDir)}), not inner work cwd (${label}): ${agyOut.reason}`
            );
          }
        }
      }

      // Round-1 P0 + Wave-2 P1-3 regressions: workspace mode (`METAFS_NODE_ID` set) when `input.cwd` is `hostRoot` must deny relative host clobbers (including outer redirections on `-C`, `(...)`, `{ ...; }`) while allowing `cd <work>` & `metafs status|snap|exec`.
      fs.mkdirSync(path.join(wsWork, "sub"), { recursive: true });
      const wsWithWorkEnv = { ...wsEnv, METAFS_WORK_DIR: wsWork };
      for (const [label, cmd, expectDeny, expectRedirToken] of [
        ["METAFS_NODE_ID + cwd=hostRoot: echo CLOBBER > README.md", "echo CLOBBER > README.md", true, ">README.md"],
        ["METAFS_NODE_ID + cwd=hostRoot: rm -f README.md", "rm -f README.md", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot: git reset --hard", "git reset --hard", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot: metafs exec > README.md", "metafs exec ws_1 --git-shim=readonly -- echo hi > README.md", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot: git -C wsWork diff >out", `git -C "${wsWork}" diff >out`, true, ">out"],
        ["METAFS_NODE_ID + cwd=hostRoot: git -C wsWork diff &>out", `git -C "${wsWork}" diff &>out`, true, "&>out"],
        ["METAFS_NODE_ID + cwd=hostRoot: git -C wsWork apply <out", `git -C "${wsWork}" apply <out`, true, "<out"],
        ["METAFS_NODE_ID + cwd=hostRoot: make -C wsWork >out", `make -C "${wsWork}" >out`, true, ">out"],
        ["METAFS_NODE_ID + cwd=hostRoot: (cd wsWork && make) >out", `(cd "${wsWork}" && make) >out`, true, ">out"],
        ["METAFS_NODE_ID + cwd=hostRoot: { cd wsWork && make; } >out", `{ cd "${wsWork}" && make; } >out`, true, ">out"],
        ["METAFS_NODE_ID + cwd=hostRoot: if cd wsWork; fi >out", `if true; then cd "${wsWork}" && make; fi >out`, true, ">out"],
        ["METAFS_NODE_ID + cwd=hostRoot: if cd wsWork && (make) fi >out (no ;)", `if true; then cd "${wsWork}" && (make) fi >out`, true, ">out"],
        ["METAFS_NODE_ID + cwd=hostRoot: if cd wsWork && (make) >/dev/null fi >out", `if true; then cd "${wsWork}" && (make) >/dev/null fi >out`, true, ">out"],
        ["METAFS_NODE_ID + cwd=hostRoot: while cd wsWork && (break) done >out (no ;)", `while false; do cd "${wsWork}" && (true) done >out`, true, ">out"],
        ["METAFS_NODE_ID + cwd=hostRoot: git -C wsWork diff (no redir)", `git -C "${wsWork}" diff`, false, null],
        ["METAFS_NODE_ID + cwd=hostRoot: git -C wsWork diff > wsWork/out", `git -C "${wsWork}" diff > "${wsWork}/out"`, false, null],
        ["METAFS_NODE_ID + cwd=hostRoot: (cd wsWork && make >out)", `(cd "${wsWork}" && make >out)`, false, null],
        ["METAFS_NODE_ID + cwd=hostRoot: { cd wsWork && make >out; }", `{ cd "${wsWork}" && make >out; }`, false, null],
        ["METAFS_NODE_ID + cwd=hostRoot: cd wsWork && echo ok > README.md", `cd "${wsWork}" && echo ok > README.md`, false, null],
        ["METAFS_NODE_ID + cwd=hostRoot: metafs status ws_1 --json", "metafs status ws_1 --json", false, null],
        ["METAFS_NODE_ID + cwd=hostRoot: metafs snap ws_1 -m ok --json", 'metafs snap ws_1 -m "ok" --json', false, null],
        ["METAFS_NODE_ID + cwd=hostRoot: metafs exec ws_1 -- rm -f README.md", "metafs exec ws_1 --git-shim=readonly -- rm -f README.md", false, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-5: metafs exec > ~/out.log", "metafs exec ws_1 -- npm test > ~/out.log", false, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-5: metafs exec > $TMPDIR/out.log", 'metafs exec ws_1 -- npm test > "$TMPDIR/out.log"', false, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-5: LOG=$(mktemp); metafs exec > $LOG", 'LOG=$(mktemp); metafs exec ws_1 -- npm test > "$LOG"', false, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-5: metafs exec | tee ~/b.log", "metafs exec ws_1 -- npm test | tee ~/b.log", false, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-7: metafs snap -m $(cat <<'EOF' don't state.db)", "metafs snap ws_1 -m \"$(cat <<'EOF'\nfix: don't break state.db\nEOF\n)\" --json", false, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-8: git init /tmp/scratch-repo", "git init /tmp/scratch-repo", false, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-8: metafs exec -- /usr/bin/git init . deny", "metafs exec ws_1 --no-slot --git-shim=readonly -- /usr/bin/git init .", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-8: metafs exec -- sh -c 'git init .' deny", 'metafs exec ws_1 --no-slot --git-shim=readonly -- sh -c "git init ."', true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-8: metafs exec -- git init deny", "metafs exec ws_1 --no-slot --git-shim=readonly -- git init", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-8: metafs exec -- sh -c 'git worktree add' deny", 'metafs exec ws_1 --no-slot --git-shim=readonly -- sh -c "git worktree add wt-local"', true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-8: metafs exec -- /usr/bin/git init /tmp/scratch-repo allow", "metafs exec ws_1 --no-slot --git-shim=readonly -- /usr/bin/git init /tmp/scratch-repo", false, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-8: metafs exec -- git init /tmp/scratch-repo allow", "metafs exec ws_1 --no-slot --git-shim=readonly -- git init /tmp/scratch-repo", false, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-9: sqlite3 .metafs/state.db deny", "sqlite3 .metafs/state.db", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-9: python app.py --db=.metafs/state.db deny", "python app.py --db=.metafs/state.db", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-9: sqlite3 --init=.metafs/state.db deny", "sqlite3 --init=.metafs/state.db", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-9: sqlite3 --init=state.db deny", "sqlite3 --init=state.db", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-9: cat .metafs/state.db deny", "cat .metafs/state.db", true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-9: sqlite3 file:README.md?mode=ro deny", 'sqlite3 "file:README.md?mode=ro"', true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-9: sqlite3 file:state.db?mode=ro deny", 'sqlite3 "file:state.db?mode=ro"', true, null],
        ["METAFS_NODE_ID + cwd=hostRoot P1-9: sqlite3 file:.metafs/state.db?mode=ro deny", 'sqlite3 "file:.metafs/state.db?mode=ro"', true, null],
      ]) {
        const res = runClaudeHook(
          "pre-tool-use",
          { cwd: realRepo, tool_name: "Bash", tool_input: { command: cmd } },
          wsWithWorkEnv
        );
        if (expectDeny) {
          assert.equal(res.hookSpecificOutput?.permissionDecision, "deny", `claude-hook workspace cwd=hostRoot must deny: ${label} -> ${JSON.stringify(res)}`);
          if (expectRedirToken) {
            const reason = res.hookSpecificOutput?.permissionDecisionReason || "";
            const outName = expectRedirToken.endsWith("out") ? "out" : "README.md";
            assert.ok(
              reason.includes(expectRedirToken) &&
                reason.includes(`/${outName}`) &&
                reason.includes(path.join(wsWork, outName)),
              `claude-hook outer redir deny must name ${expectRedirToken}, host target, and ${path.join(wsWork, outName)} (${label}): ${reason}`
            );
          }
        } else {
          assert.deepEqual(res, {}, `claude-hook workspace cwd=hostRoot must allow: ${label} -> ${JSON.stringify(res)}`);
        }
      }
      const wsWriteHostErr = runClaudeHook(
        "pre-tool-use",
        { cwd: wsWork, tool_name: "Write", tool_input: { file_path: path.join(realRepo, "src", "app.js") } },
        wsEnv
      );
      assert.ok(
        wsWriteHostErr.hookSpecificOutput?.permissionDecisionReason?.includes(path.join("src", "app.js")) &&
          wsWriteHostErr.hookSpecificOutput?.permissionDecisionReason?.includes(path.join(wsWork, "src", "app.js")),
        `claude-hook host write deny must suggest exact remapped work/ path: ${JSON.stringify(wsWriteHostErr)}`
      );
      const hostCdWorkGitInit = runClaudeHook(
        "pre-tool-use",
        { cwd: repoDir, tool_name: "Bash", tool_input: { command: "cd .metafs/nodes/ws_1/work && git init" } }
      );
      assert.equal(hostCdWorkGitInit.hookSpecificOutput?.permissionDecision, "deny", "claude-hook host must deny cd .../work && git init");
      const hostAllowSrc = runClaudeHook(
        "pre-tool-use",
        { cwd: repoDir, tool_name: "Write", tool_input: { file_path: path.join(repoDir, "src", "app.js") } }
      );
      assert.deepEqual(hostAllowSrc, {}, "claude-hook host must allow host repo src/app.js");
      const hostAllowNodeWork = runClaudeHook(
        "pre-tool-use",
        { cwd: repoDir, tool_name: "Write", tool_input: { file_path: path.join(repoDir, ".metafs", "nodes", "ws_1", "work", "app.js") } }
      );
      assert.deepEqual(hostAllowNodeWork, {}, "claude-hook host must allow .metafs/nodes/<id>/work/app.js");

      // Inferred SubagentStart & SessionStart from inside work/ without METAFS_NODE_ID (bypasses Layer-1/2 .git barriers).
      const inferredSub = runClaudeHook(
        "subagent-start",
        { cwd: wsWork, hook_event_name: "SubagentStart" },
        nativeEnv
      );
      assert.equal(inferredSub.hookSpecificOutput?.hookEventName, "SubagentStart");
      assert.match(inferredSub.hookSpecificOutput?.additionalContext || "", /ws_cc_guard/);
      assert.match(inferredSub.hookSpecificOutput?.additionalContext || "", /inferred from cwd/);
      const ssProbeDir = path.join(repoDir, ".metafs", "nodes", "ws_ss_probe", "work");
      fs.mkdirSync(ssProbeDir, { recursive: true });
      try {
        const ssInWork = runClaudeHook("session-start", { cwd: ssProbeDir, hook_event_name: "SessionStart" });
        assert.equal(ssInWork.hookSpecificOutput?.hookEventName, "SessionStart");
        assert.match(ssInWork.hookSpecificOutput?.additionalContext || "", /Repo initialized/);
      } finally {
        fs.rmSync(path.join(repoDir, ".metafs", "nodes", "ws_ss_probe"), { recursive: true, force: true });
      }

      // Workspace mode (both METAFS_NODE_ID set and inferred) blocks worktree escapes, Bash host-path/traversal/control-plane accesses, & NotebookEdit/write_file.
      for (const [modeLabel, envSet] of [
        ["env METAFS_NODE_ID", wsEnv],
        ["inferred cwd", nativeEnv],
      ]) {
        for (const [caseLabel, payload] of [
          ["EnterWorktree", { cwd: wsWork, tool_name: "EnterWorktree", tool_input: {} }],
          ["Agent worktree", { cwd: wsWork, tool_name: "Agent", tool_input: { isolation: "worktree" } }],
          ["Bash git -C worktree add", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `git -C ${realRepo} worktree add /tmp/wt HEAD` } }],
          ["Bash quoted git -C worktree add", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `git -C "${realRepo}" worktree add ../wt-escape` } }],
          ["Bash quoted git -C init", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `git -C "${wsWork}" init` } }],
          ["Bash rm host realRepo README", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `rm -f ${realRepo}/README.md` } }],
          ["Bash rm host symRepo README", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `rm -f ${symRepo}/README.md` } }],
          ["Bash workRoot/../ traversal", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `cat ${wsWork}/../../../../README.md` } }],
          ["Bash workRoot/a:b/../ colon traversal", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `cat "${wsWork}/a:b/../../../../../README.md"` } }],
          ["Bash quote-spliced workRoot/../ traversal", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `cat "${wsWork}"/../../../../README.md` } }],
          ["Bash relative ../../../../README.md", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "rm -f ../../../../README.md" } }],
          ["Bash relative ../../ws_other/work/secret.txt", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cat ../../ws_other/work/secret.txt" } }],
          ["Bash relative ../../../config.json", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "rm -f ../../../config.json" } }],
          ["Bash relative ../index", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cat ../index" } }],
          ["Bash cd .. escape", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cd .. && cat index" } }],
          ["Bash cd sub || cat ../index short-circuit bypass", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cd sub || cat ../index" } }],
          ["Bash .metafs/state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "sqlite3 .metafs/state.db" } }],
          ["Bash ../../state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cat ../../state.db" } }],
          ["Bash METAFS_HOME resources.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `rm -f ${fakeMetafsHome}/resources.db` } }],
          ["Bash write redirect own runtime bindings", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `echo '{}' > ${wsRuntime}/bindings.json` } }],
          ["Bash git -C sub outer > ../index escape", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git -C sub diff > ../index" } }],
          ["Bash make -C sub outer > ../index escape", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "make -C sub > ../index" } }],
          ["Bash subshell (cd sub) outer > ../index escape", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "(cd sub && echo ok) > ../index" } }],
          ["Bash brace { cd sub; } outer > ../index escape", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "{ cd sub && echo ok; } > ../index" } }],
          ["Bash post-subshell fi > ../index escape (no ;)", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "if true; then cd sub && (echo PWN) fi > ../index" } }],
          ["Bash post-subshell done > ../index escape (no ;)", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "while false; do cd sub && (echo PWN) done > ../index" } }],
          ["Bash post-subshell if (true) then cd / escape", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "if (true) then cd / && ls; fi" } }],
          ["Bash post-subshell (true) else cd / escape", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "if false; then (true) else cd / && ls; fi" } }],
          ["Bash post-subshell while (true) do cd / escape", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "while (true) do cd / && ls; break; done" } }],
          ["Bash post-subshell if (true) then git init", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "if (true) then git init; fi" } }],
          ["Bash P1-8 git init . inside work/", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git init ." } }],
          ["Bash P1-8 git init hostRoot", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `git init "${realRepo}"` } }],
          ["Bash P1-8 git init --separate-git-dir=.git /tmp/scratch", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git init --separate-git-dir=.git /tmp/scratch-repo" } }],
          ["Bash P1-8 metafs exec -- /usr/bin/git init .", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "metafs exec w1 --no-slot --git-shim=readonly -- /usr/bin/git init ." } }],
          ["Bash P1-8 metafs exec -- sh -c 'git init .'", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'metafs exec w1 --no-slot --git-shim=readonly -- sh -c "git init ."' } }],
          ["Bash P1-8 metafs exec -- git init", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "metafs exec w1 --no-slot --git-shim=readonly -- git init" } }],
          ["Bash P1-8 metafs exec -- sh -c 'git worktree add wt-local'", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'metafs exec w1 --no-slot --git-shim=readonly -- sh -c "git worktree add wt-local"' } }],
          ["Bash P1-9 sqlite3 .metafs/state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "sqlite3 .metafs/state.db" } }],
          ["Bash P1-9 python app.py --db=.metafs/state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "python app.py --db=.metafs/state.db" } }],
          ["Bash P1-9 echo x > .metafs/state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "echo x > .metafs/state.db" } }],
          ["Bash P1-9 echo .metafs/ | tee ../../../README.md", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'echo ".metafs/" | tee ../../../README.md' } }],
          ["Bash P1-9 grep foo ../.metafs/state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "grep foo ../.metafs/state.db" } }],
          ["Bash P1-9 cat ../.metafs/state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cat ../.metafs/state.db" } }],
          ["Bash P1-9 cat ../../state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cat ../../state.db" } }],
          ["Bash P1-9 python app.py --db=../../state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "python app.py --db=../../state.db" } }],
          ["Bash P1-9 rm -f ~/.metafs/resources.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "rm -f ~/.metafs/resources.db" } }],
          ["Bash P1-9 python3 -c open(../../state.db)", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'python3 -c \'open("../../state.db")\'' } }],
          ["Bash P1-9 python3 -c open(../index)", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'python3 -c \'open("../index")\'' } }],
          ["Bash P1-9 node -e readFileSync(../../state.db)", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'node -e \'fs.readFileSync("../../state.db")\'' } }],
          ["Bash P1-9 sqlite3 file:../../state.db?mode=ro", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'sqlite3 "file:../../state.db?mode=ro"' } }],
          ["Bash P1-9 sqlite3 file:///host/.metafs/state.db?mode=ro", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `sqlite3 "file://${realRepo}/.metafs/state.db?mode=ro"` } }],
          ["Bash case (a) { cd /; } escape", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "case x in (a) { cd / && ls; } ;; esac" } }],
          ["write_file Path host", { cwd: wsWork, tool_name: "write_file", tool_input: { Path: path.join(realRepo, "src", "host.js") } }],
          ["NotebookEdit host notebook", { cwd: wsWork, tool_name: "NotebookEdit", tool_input: { notebook_path: path.join(realRepo, "nb.ipynb") } }],
        ]) {
          const res = runClaudeHook("pre-tool-use", payload, envSet);
          assert.equal(res.hookSpecificOutput?.permissionDecision, "deny", `claude-hook ${modeLabel} must deny ${caseLabel}`);
        }
        for (const [caseLabel, payload] of [
          ["Bash own work ls", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `ls ${wsWork}` } }],
          ["Bash own work colon dir file", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `cat "${wsWork}/a:b/app.js"` } }],
          ["Bash intra-work cat sub/../app.js", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cat sub/../app.js" } }],
          ["Bash intra-work cd sub && cat ../app.js", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cd sub && cat ../app.js" } }],
          ["Bash git -C sub diff >out", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git -C sub diff >out" } }],
          ["Bash make -C sub >out", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "make -C sub >out" } }],
          ["Bash (cd sub && echo ok) >out", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "(cd sub && echo ok) >out" } }],
          ["Bash { cd sub && echo ok; } >out", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "{ cd sub && echo ok; } >out" } }],
          ["Bash read own runtime bindings", { cwd: wsWork, tool_name: "Bash", tool_input: { command: `cat ${wsRuntime}/bindings.json` } }],
          ["Bash rg quoted state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'rg "state.db" src/' } }],
          ["Bash grep quoted ro-gitdir", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'grep -rn "ro-gitdir" docs/' } }],
          ["Bash echo quoted .metafs", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'echo "Remember to exclude .metafs in tsconfig" > notes.md' } }],
          ["Bash metafs snap quoted &&", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'metafs snap w1 -m "handle a && b" --json' } }],
          ["Bash P1-5 metafs exec > ~/out.log", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "metafs exec n1 -- npm test > ~/out.log" } }],
          ["Bash P1-5 metafs exec > $TMPDIR/out.log", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'metafs exec n1 -- npm test > "$TMPDIR/out.log"' } }],
          ["Bash P1-5 LOG=$(mktemp); metafs exec > $LOG", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'LOG=$(mktemp); metafs exec n1 -- npm test > "$LOG"' } }],
          ["Bash P1-5 metafs exec | tee ~/b.log", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "metafs exec n1 -- npm test | tee ~/b.log" } }],
          ["Bash P1-6 ls **/*.ts", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "ls **/*.ts" } }],
          ["Bash P1-6 npx eslint **/*.js", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "npx eslint **/*.js" } }],
          ["Bash P1-6 rg foo **/*.zig", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "rg foo **/*.zig" } }],
          ["Bash P1-7 git commit -m $(cat <<'EOF' don't worktree add)", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git commit -m \"$(cat <<'EOF'\nfix: don't use git worktree add in docs\nEOF\n)\"" } }],
          ["Bash P1-7 metafs snap -m $(cat <<'EOF' don't state.db)", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "metafs snap w1 -m \"$(cat <<'EOF'\nfix: don't break state.db\nEOF\n)\"" } }],
          ["Bash P1-7 echo $(cat <<'EOF' don't state.db) > notes.md", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "echo \"$(cat <<'EOF'\ndon't touch state.db\nEOF\n)\" > notes.md" } }],
          ["Bash P1-8 git init /tmp/scratch-repo", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git init /tmp/scratch-repo" } }],
          ["Bash P1-8 git init -b main /tmp/scratch-repo", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git init -b main /tmp/scratch-repo" } }],
          ["Bash P1-8 git -C /tmp/scratch-repo init", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git -C /tmp/scratch-repo init" } }],
          ["Bash P1-8 TMP=$(mktemp -d); git init $TMP", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'TMP=$(mktemp -d); git init "$TMP"' } }],
          ["Bash P1-8 metafs exec -- /usr/bin/git init /tmp/scratch-repo", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "metafs exec w1 --no-slot --git-shim=readonly -- /usr/bin/git init /tmp/scratch-repo" } }],
          ["Bash P1-8 metafs exec -- git init /tmp/scratch-repo", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "metafs exec w1 --no-slot --git-shim=readonly -- git init /tmp/scratch-repo" } }],
          ["Bash P1-9 unquoted grep -rn state.db src", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "grep -rn state.db src" } }],
          ["Bash P1-9 unquoted rg state.db src", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "rg state.db src" } }],
          ["Bash P1-9 unquoted git grep ro-gitdir", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git grep ro-gitdir" } }],
          ["Bash P1-9 echo .metafs/ >> .dockerignore", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'echo ".metafs/" >> .dockerignore' } }],
          ["Bash P1-9 echo .metafs/ | tee -a .dockerignore", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'echo ".metafs/" | tee -a .dockerignore' } }],
          ["Bash P1-9 printf .metafs/ >> .gitignore", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'printf "%s\\n" ".metafs/" >> .gitignore' } }],
          ["Bash P1-9 git commit -m ignore .metafs/", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'git commit -m "ignore .metafs/"' } }],
          ["Bash P1-9 git tag -m .metafs/ layout", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'git tag -a v1.0 -m "docs: .metafs/ layout"' } }],
          ["Bash P1-9 gh pr create --title/--body .metafs/", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'gh pr create --title "ignore .metafs/" --body "excludes .metafs/ and state.db"' } }],
          ["Bash P1-9 metafs snap -m .metafs/nodes layout", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'metafs snap w1 -m "docs: describe .metafs/nodes layout"' } }],
          ["Bash P1-9 grep -rn .metafs/ docs", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'grep -rn ".metafs/" docs' } }],
          ["Bash P1-9 rg .metafs/ src", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "rg '.metafs/' src" } }],
          ["Bash P1-9 cat data/state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cat data/state.db" } }],
          ["Bash P1-9 ls -la data/state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "ls -la data/state.db" } }],
          ["Bash P1-9 sqlite3 state.db .tables", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "sqlite3 state.db .tables" } }],
          ["Bash P1-9 python app.py --db=state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "python app.py --db=state.db" } }],
          ["Bash P1-9 rm -f data/state.db-wal", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "rm -f data/state.db-wal" } }],
          ["Bash P1-9 grep foo state.db file arg", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "grep foo state.db" } }],
          ["Bash P1-9 python3 -c open(state.db)", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'python3 -c \'open("state.db")\'' } }],
          ["Bash P1-9 python3 -c open(data/state.db)", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'python3 -c \'open("data/state.db")\'' } }],
          ["Bash P1-9 sqlite3 file:state.db?mode=ro", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'sqlite3 "file:state.db?mode=ro"' } }],
          ["Bash P1-9 git diff v2.0.2..HEAD", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "git diff v2.0.2..HEAD" } }],
          ["Bash P1-9 rg foo..bar src/", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "rg 'foo..bar' src/" } }],
          ["Bash P1-9 echo ellipsis ...", { cwd: wsWork, tool_name: "Bash", tool_input: { command: 'echo "..."' } }],
          ["Bash P1-9 cat >> .gitignore <<'EOF' .metafs/", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cat >> .gitignore <<'EOF'\n.metafs/\nEOF" } }],
          ["Bash P1-9 cat >> .gitignore <<'EOF' .metafs/ + state.db", { cwd: wsWork, tool_name: "Bash", tool_input: { command: "cat >> .gitignore <<'EOF'\n.metafs/\nstate.db\nEOF" } }],
          ["Write own work data/state.db", { cwd: wsWork, tool_name: "Write", tool_input: { file_path: path.join(wsWork, "data", "state.db") } }],
          ["NotebookEdit own work notebook", { cwd: wsWork, tool_name: "NotebookEdit", tool_input: { notebook_path: path.join(wsWork, "nb.ipynb") } }],
        ]) {
          const res = runClaudeHook("pre-tool-use", payload, envSet);
          assert.deepEqual(res, {}, `claude-hook ${modeLabel} must allow ${caseLabel}: ${JSON.stringify(res)}`);
        }
      }

      // External --ws-root via METAFS_WORK_DIR allows own external work/ while blocking host repo writes & Bash mutations.
      const extWork = path.join(ccGuardTmp, "ext-ws", "ws_ext", "work");
      const extRt = path.join(realRepo, ".metafs", "runtime", "ws_ext");
      fs.mkdirSync(extWork, { recursive: true });
      fs.mkdirSync(extRt, { recursive: true });
      fs.writeFileSync(path.join(extRt, "bindings.json"), "{\"slot\":1}\n");
      const extEnv = {
        METAFS_NODE_ID: "ws_ext",
        METAFS_WORK_DIR: extWork,
        METAFS_HOME: fakeMetafsHome,
        METAFS_BINDINGS_FILE: path.join(extRt, "bindings.json"),
      };
      const extAllow = runClaudeHook(
        "pre-tool-use",
        { cwd: extWork, tool_name: "Write", tool_input: { file_path: path.join(extWork, "app.js") } },
        extEnv
      );
      assert.deepEqual(extAllow, {}, "claude-hook must allow Write inside external METAFS_WORK_DIR");
      const extDenyHost = runClaudeHook(
        "pre-tool-use",
        { cwd: extWork, tool_name: "Write", tool_input: { file_path: path.join(realRepo, "src", "app.js") } },
        extEnv
      );
      assert.equal(extDenyHost.hookSpecificOutput?.permissionDecision, "deny", "claude-hook must deny host Write from external METAFS_WORK_DIR");
      const extDenyBashHost = runClaudeHook(
        "pre-tool-use",
        { cwd: extWork, tool_name: "Bash", tool_input: { command: `rm -f ${realRepo}/README.md` } },
        extEnv
      );
      assert.equal(extDenyBashHost.hookSpecificOutput?.permissionDecision, "deny", "claude-hook must deny host Bash rm from external METAFS_WORK_DIR");
      const extDenyBashEscape = runClaudeHook(
        "pre-tool-use",
        { cwd: extWork, tool_name: "Bash", tool_input: { command: `cat ${extWork}/../../ws_other/work/secret.txt` } },
        extEnv
      );
      assert.equal(extDenyBashEscape.hookSpecificOutput?.permissionDecision, "deny", "claude-hook must deny external work/../ traversal");
    } finally {
      fs.rmSync(ccGuardTmp, { recursive: true, force: true });
    }
    console.log(`PASS 3/8: SessionStart & PreToolUse across AGY (${preCases.length}/${preCases.length}) and Claude/Codex (37/37)`);

    // 5. Test MCP server over real stdio JSON-RPC pipe (Phase 1 + Phase 2).
    const client = new McpClient(testEnv);
    try {
      const init = await client.request("initialize", {
        protocolVersion: "2025-03-26",
        capabilities: {},
        clientInfo: { name: "test", version: "1.0.0" },
      });
      assert.equal(init.result.protocolVersion, "2025-03-26");
      assert.equal(init.result.serverInfo.name, "metafs-core");
      assert.ok(init.result.capabilities?.tools, "initialize missing capabilities.tools");
      assert.ok(init.result.capabilities?.resources, "initialize missing capabilities.resources");
      client.notify("notifications/initialized", {});

      const ping = await client.request("ping", {});
      assert.deepEqual(ping.result, {});

      const listed = await client.request("tools/list", {});
      const toolsByName = new Map(listed.result.tools.map((t) => [t.name, t]));
      assert.deepEqual(
        [...toolsByName.keys()].sort(),
        [
          "app_studio_action",
          "app_studio_diff",
          "app_studio_state",
          "metafs_overview",
          "metafs_prepare_worker",
          "metafs_studio",
        ]
      );

      const modelVisible = listed.result.tools
        .filter((t) => !Array.isArray(t._meta?.ui?.visibility) || t._meta.ui.visibility.includes("model"))
        .map((t) => t.name)
        .sort();
      assert.deepEqual(modelVisible, ["metafs_overview", "metafs_prepare_worker", "metafs_studio"]);

      const studioTool = toolsByName.get("metafs_studio");
      assert.equal(studioTool._meta?.ui?.resourceUri, "ui://metafs/studio.html");
      const entrypointTypes = new Set(
        (studioTool._meta?.["com.google.antigravity/ui"]?.entrypoints || []).map((e) => e.type)
      );
      assert.ok(entrypointTypes.has("aux_pane"), "metafs_studio missing aux_pane entrypoint");
      assert.ok(entrypointTypes.has("global"), "metafs_studio missing global entrypoint");

      for (const appToolName of ["app_studio_state", "app_studio_diff", "app_studio_action"]) {
        const tool = toolsByName.get(appToolName);
        const visibility = tool._meta?.ui?.visibility;
        assert.ok(Array.isArray(visibility), `${appToolName} missing _meta.ui.visibility array`);
        assert.ok(visibility.includes("app"), `${appToolName} visibility missing "app"`);
        assert.ok(!visibility.includes("model"), `${appToolName} visibility must exclude "model"`);
      }

      const resList = await client.request("resources/list", {});
      const studioRes = (resList.result?.resources || []).find((r) => r.uri === "ui://metafs/studio.html");
      assert.ok(studioRes, "resources/list missing ui://metafs/studio.html");
      assert.equal(studioRes.mimeType, "text/html;profile=mcp-app");
      assert.equal(studioRes._meta?.ui?.prefersBorder, false);

      const resRead = await client.request("resources/read", { uri: "ui://metafs/studio.html" });
      assert.equal(resRead.result?.contents?.length, 1);
      const studioHtml = resRead.result.contents[0];
      assert.equal(studioHtml.uri, "ui://metafs/studio.html");
      assert.equal(studioHtml.mimeType, "text/html;profile=mcp-app");
      assert.equal(studioHtml._meta?.ui?.prefersBorder, false);
      assert.equal(typeof studioHtml.text, "string");
      assert.ok(studioHtml.text.length > 0, "studio.html must be non-empty");
      const htmlBytes = Buffer.byteLength(studioHtml.text, "utf8");
      assert.ok(htmlBytes < 10 * 1024 * 1024, `studio.html exceeds 10 MiB (${htmlBytes} bytes)`);
      const extTagMatch = studioHtml.text.match(/<(?:script|link)\b[^>]*https?:\/\//i);
      assert.equal(extTagMatch, null, `External http(s) script/link tag found in studio.html: ${extTagMatch?.[0]}`);
      console.log(
        `PASS 4/8: MCP capabilities, tools/list (3 model + 3 app-only), resources/list & resources/read (${htmlBytes} bytes)`
      );

      const ov1 = await client.request("tools/call", {
        name: "metafs_overview",
        arguments: { cwd: repoDir, toolSummary: "Check overview" },
      });
      assert.equal(ov1.result.isError, false);
      const ov1Data = JSON.parse(ov1.result.content[0].text);
      assert.equal(ov1Data.ok, true);
      assert.equal(ov1Data.summary.active_locks_count, 0);
      assert.ok(Array.isArray(ov1Data.leases?.resource_locks), "leases.resource_locks must be an array");
      assert.equal(ov1Data.summary.workspace_count, 0);
      assert.equal(ov1Data.summary.host_dirty_count, 0);

      const multilineScope = "- src/parser.zig\n\t- src/ast.zig";
      const multilineDone = "1. zig build test\n\t2. Verify clean diff";

      const prepDry = await client.request("tools/call", {
        name: "metafs_prepare_worker",
        arguments: {
          cwd: repoDir,
          name: "w-parser",
          owner_scope: multilineScope,
          done_criteria: multilineDone,
          dry_run: true,
          toolSummary: "Dry-run prepare worker",
        },
      });
      assert.equal(prepDry.result.isError, false);
      const dryData = JSON.parse(prepDry.result.content[0].text);
      assert.equal(dryData.ok, true);
      assert.equal(dryData.dry_run, true);
      assert.ok(Object.prototype.hasOwnProperty.call(dryData, "warm_cache"), "dry-run prepare_worker missing warm_cache");
      assert.deepEqual(dryData.recommended_subagent_call, { TypeName: "self", Workspace: "inherit" });
      assert.equal(dryData.recommended_swarm_call.workspace, "inherit");
      const dryFirstLine = dryData.worker_brief.split("\n")[0];
      assert.match(
        dryFirstLine,
        /^\[metafs-jail v1 ws=w-parser node=.* shim=readonly host=\S+ work=\S+\]$/,
        `dry-run worker_brief missing line-1 jail marker: ${dryFirstLine}`
      );
      assert.ok(dryData.worker_brief.includes(multilineScope), "dry-run worker_brief lost multiline owner_scope");
      assert.ok(dryData.worker_brief.includes(multilineDone), "dry-run worker_brief lost multiline done_criteria");

      const prepReal = await client.request("tools/call", {
        name: "metafs_prepare_worker",
        arguments: {
          cwd: repoDir,
          name: "w-parser",
          owner_scope: multilineScope,
          done_criteria: multilineDone,
          git_shim: "readonly",
          toolSummary: "Prepare worker workspace",
        },
      });
      assert.equal(prepReal.result.isError, false);
      const realData = JSON.parse(prepReal.result.content[0].text);
      assert.equal(realData.ok, true);
      assert.equal(realData.dry_run, false);
      assert.ok(Object.prototype.hasOwnProperty.call(realData, "warm_cache"), "real prepare_worker missing warm_cache");
      assert.deepEqual(realData.recommended_subagent_call, { TypeName: "self", Workspace: "inherit" });
      assert.ok(fs.existsSync(realData.work_path), "created work_path does not exist");
      const realFirstLine = realData.worker_brief.split("\n")[0];
      const expectedMarker = `[metafs-jail v1 ws=w-parser node=${realData.node_id || ""} shim=readonly host=${encodeURIComponent(repoDir)} work=${encodeURIComponent(realData.work_path)}]`;
      assert.equal(realFirstLine, expectedMarker, `worker_brief line 1 mismatch: ${realFirstLine}`);
      assert.ok(realData.worker_brief.includes(realData.work_path), "worker_brief missing work_path");
      assert.ok(realData.worker_brief.includes("--git-shim=readonly"), "worker_brief missing --git-shim=readonly");
      assert.ok(realData.worker_brief.includes(multilineScope), "worker_brief missing multiline owner_scope");
      assert.ok(realData.worker_brief.includes(multilineDone), "worker_brief missing multiline done_criteria");
      assert.ok(realData.worker_brief.includes("Reply directly to the caller"), "default subagent mode handoff missing");

      const prepSwarm = await client.request("tools/call", {
        name: "metafs_prepare_worker",
        arguments: {
          cwd: repoDir,
          name: "w-swarm-dry",
          owner_scope: "scope",
          done_criteria: "done",
          mode: "swarm",
          dry_run: true,
        },
      });
      assert.equal(prepSwarm.result.isError, false);
      const swarmData = JSON.parse(prepSwarm.result.content[0].text);
      assert.ok(swarmData.worker_brief.includes("@coordinator [done]"), "swarm mode handoff missing");

      const ov2 = await client.request("tools/call", {
        name: "metafs_overview",
        arguments: { cwd: repoDir },
      });
      const ov2Data = JSON.parse(ov2.result.content[0].text);
      assert.equal(ov2Data.summary.workspace_count, 1);
      assert.equal(ov2Data.workspaces[0].name, "w-parser");
      console.log("PASS 5/8: Phase 1 overview and prepare_worker (dry-run, real, jail marker, multiline brief)");

      // 6. Test Phase 2 MetaFS Studio tools (metafs_studio, app_studio_state, app_studio_diff).
      const studioOpen = await client.request("tools/call", {
        name: "metafs_studio",
        arguments: { cwd: repoDir },
      });
      assert.equal(studioOpen.result.isError, false);
      assert.equal(studioOpen.result.structuredContent?.ok, true);
      assert.equal(studioOpen.result.structuredContent?.initialized, true);
      assert.equal(studioOpen.result.structuredContent?.summary?.workspace_count, 1);

      const state1 = await client.request("tools/call", {
        name: "app_studio_state",
        arguments: { cwd: repoDir, include_deleted: true },
      });
      assert.equal(state1.result.isError, false);
      const state1Data = state1.result.structuredContent;
      assert.equal(state1Data?.ok, true);
      assert.equal(state1Data.workspaces.length, 1);
      assert.equal(state1Data.workspaces[0].name, "w-parser");
      assert.ok(Array.isArray(state1Data.deleted), "app_studio_state missing deleted array");
      assert.ok(Array.isArray(state1Data.pins), "app_studio_state missing pins array");
      assert.ok(Array.isArray(state1Data.ops), "app_studio_state missing ops array");

      fs.writeFileSync(path.join(realData.work_path, "hello.txt"), "v1\nv2-studio-diff\n");
      const diffRes = await client.request("tools/call", {
        name: "app_studio_diff",
        arguments: { cwd: repoDir, from: "w-parser@base", to: "w-parser" },
      });
      assert.equal(diffRes.result.isError, false);
      const diffData = diffRes.result.structuredContent;
      assert.equal(diffData?.ok, true);
      assert.ok(diffData.files_changed >= 1, `expected files_changed >= 1, got ${diffData.files_changed}`);
      assert.ok(diffData.additions >= 1, `expected additions >= 1, got ${diffData.additions}`);
      assert.ok(diffData.patch.includes("v2-studio-diff"), "diff patch missing expected edit");
      assert.equal(diffData.truncated, false);
      console.log("PASS 6/8: metafs_studio, app_studio_state (include_deleted), and app_studio_diff");

      // 7. Test app_studio_action (invalid verb + snap/pin/unpin/doctor/rm dry_run & real) + 0 leaked refs.
      const badAction = await client.request("tools/call", {
        name: "app_studio_action",
        arguments: { cwd: repoDir, action: "bogus" },
      });
      assert.equal(badAction.result.isError, true);
      assert.equal(badAction.result.structuredContent?.error?.code, "INVALID_ARGS");

      const actionChecks = [
        ["snap dry_run", { action: "snap", ws: "w-parser", message: "studio snap", dry_run: true }, true],
        ["snap real", { action: "snap", ws: "w-parser", message: "studio snap", dry_run: false }, false],
        ["pin dry_run", { action: "pin", target: "w-parser@tip", pin_name: "studio-pin", dry_run: true }, true],
        ["pin real", { action: "pin", target: "w-parser@tip", pin_name: "studio-pin", dry_run: false }, false],
        ["unpin dry_run", { action: "unpin", pin_name: "studio-pin", dry_run: true }, true],
        ["unpin real", { action: "unpin", pin_name: "studio-pin", dry_run: false }, false],
        ["doctor dry_run", { action: "doctor", dry_run: true }, true],
        ["doctor real", { action: "doctor", dry_run: false }, false],
        ["rm dry_run", { action: "rm", ws: "w-parser", discard_unexported: true, dry_run: true }, true],
        ["rm real", { action: "rm", ws: "w-parser", discard_unexported: true, dry_run: false }, false],
      ];

      for (const [label, actionArgs, expectDryRun] of actionChecks) {
        const res = await client.request("tools/call", {
          name: "app_studio_action",
          arguments: { cwd: repoDir, ...actionArgs },
        });
        assert.equal(res.result.isError, false, `app_studio_action failed (${label}): ${JSON.stringify(res.result)}`);
        const data = res.result.structuredContent;
        assert.equal(data?.ok, true, `app_studio_action ok!=true (${label}): ${JSON.stringify(data)}`);
        assert.equal(data?.dry_run, expectDryRun, `app_studio_action dry_run mismatch (${label})`);
        if (label === "pin real") {
          const stPin = await client.request("tools/call", {
            name: "app_studio_state",
            arguments: { cwd: repoDir },
          });
          assert.equal(stPin.result.structuredContent?.summary?.pin_count, 1, "expected 1 pin after pin real");
        }
        if (label === "rm dry_run") {
          const stRmDry = await client.request("tools/call", {
            name: "app_studio_state",
            arguments: { cwd: repoDir },
          });
          assert.equal(stRmDry.result.structuredContent?.summary?.workspace_count, 1, "rm dry_run removed workspace");
        }
      }

      const stateAfterRm = await client.request("tools/call", {
        name: "app_studio_state",
        arguments: { cwd: repoDir, include_deleted: true },
      });
      assert.equal(stateAfterRm.result.isError, false);
      const afterData = stateAfterRm.result.structuredContent;
      assert.equal(afterData?.summary?.workspace_count, 0);
      assert.ok(
        afterData?.deleted?.some((d) => d.name === "w-parser"),
        `expected deleted audit row for w-parser, got ${JSON.stringify(afterData?.deleted)}`
      );

      const refsOut = execFileSync("git", ["for-each-ref", "refs/metafs"], {
        cwd: repoDir,
        env: gitEnv,
        encoding: "utf8",
      });
      assert.equal(refsOut.trim(), "", "Expected 0 refs/metafs after rm");
      console.log("PASS 7/8: app_studio_action (snap/pin/unpin/doctor/rm dry_run+real), deleted audit, and 0 leaked refs");
    } finally {
      client.close();
    }

    // 8. Studio UI CLI v2 regression assertions + full PreToolUse Path-Jail E2E suite.
    const studioSrc = fs.readFileSync(path.join(PLUGIN_DIR, "studio-ui", "src", "studio.ts"), "utf8");
    const studioDist = fs.readFileSync(path.join(PLUGIN_DIR, "dist", "studio.html"), "utf8");
    for (const [label, text] of [
      ["studio.ts", studioSrc],
      ["dist/studio.html", studioDist],
    ]) {
      assert.ok(text.includes("@cursor"), `${label} missing @cursor selector`);
      assert.ok(text.includes("@ckpt-"), `${label} missing @ckpt- selector`);
      assert.ok(!text.includes("@head"), `${label} must not contain stale @head selector`);
      assert.ok(!text.includes("ws@1"), `${label} must not contain stale ws@1 placeholder`);
      assert.ok(!text.includes("ws@seq"), `${label} must not contain stale ws@seq placeholder`);
      assert.ok(text.includes("Message *"), `${label} snap modal must mark Message * required`);
      assert.ok(text.includes("Commit message *"), `${label} export modal must mark Commit message * required`);
    }

    const jailTmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "metafs-jail-e2e-"));
    try {
      const jailCacheDir = path.join(jailTmpDir, "cache");
      const jailWorkDir = path.join(jailTmpDir, "work");
      fs.mkdirSync(jailCacheDir, { recursive: true });
      fs.mkdirSync(jailWorkDir, { recursive: true });

      const jailWs = "w-jail";
      const jailMarker = `[metafs-jail v1 ws=${jailWs} node=ws_jail01 shim=readonly host=${encodeURIComponent(repoDir)} work=${encodeURIComponent(jailWorkDir)}]`;
      const jailEnv = { ...testEnv, METAFS_JAIL_CACHE_DIR: jailCacheDir };

      // 8a. Coordinator transcripts (marker inside MODEL or GENERIC step) must NOT be jailed.
      const coordModelTranscript = path.join(jailTmpDir, "coord-model.jsonl");
      fs.writeFileSync(
        coordModelTranscript,
        `${JSON.stringify({ source: "MODEL", type: "TEXT", content: `Here is the brief:\n${jailMarker}` })}\n`,
        "utf8"
      );
      const coordModelRes = runHook(
        "pre-tool-use.mjs",
        {
          cwd: repoDir,
          conversationId: "conv-coord-model",
          transcriptPath: coordModelTranscript,
          toolCall: { name: "edit_file", args: { Path: path.join(repoDir, "hello.txt") } },
        },
        jailEnv
      );
      assert.equal(coordModelRes.decision, "allow", "coordinator MODEL transcript must allow edit_file");
      assert.equal(coordModelRes.overwrite, undefined, "coordinator MODEL transcript must not be jailed/overwritten");

      const coordGenericTranscript = path.join(jailTmpDir, "coord-generic.jsonl");
      fs.writeFileSync(
        coordGenericTranscript,
        `${JSON.stringify({
          source: "SYSTEM",
          type: "GENERIC",
          content: `[Message] timestamp=2026-12-27T00:00:00Z sender=coord content=${jailMarker}`,
        })}\n`,
        "utf8"
      );
      const coordGenericRes = runHook(
        "pre-tool-use.mjs",
        {
          cwd: repoDir,
          conversationId: "conv-coord-generic",
          transcriptPath: coordGenericTranscript,
          toolCall: { name: "edit_file", args: { Path: path.join(repoDir, "hello.txt") } },
        },
        jailEnv
      );
      assert.equal(coordGenericRes.decision, "allow", "coordinator GENERIC transcript must allow edit_file");
      assert.equal(coordGenericRes.overwrite, undefined, "coordinator GENERIC transcript must not be jailed/overwritten");

      // 8b. Subagent transcript with SYSTEM / SYSTEM_MESSAGE [Message] ... sender=... content=[metafs-jail v1 ...] -> JAILED.
      const subagentTranscript = path.join(jailTmpDir, "subagent.jsonl");
      fs.writeFileSync(
        subagentTranscript,
        `${JSON.stringify({
          source: "SYSTEM",
          type: "SYSTEM_MESSAGE",
          content: `[Message] timestamp=2026-12-27T00:00:00Z sender=coord-id content=${jailMarker}\nYou are isolated.`,
        })}\n`,
        "utf8"
      );
      const runJailed = (toolCall) =>
        runHook(
          "pre-tool-use.mjs",
          {
            cwd: repoDir,
            conversationId: "conv-subagent-jailed",
            transcriptPath: subagentTranscript,
            toolCall,
          },
          jailEnv
        );

      const hostHello = path.join(repoDir, "hello.txt");
      const workHello = path.join(jailWorkDir, "hello.txt");
      for (const fileTool of ["edit_file", "write_file", "read_file"]) {
        const res = runJailed({ name: fileTool, args: { Path: hostHello } });
        assert.equal(res.decision, "allow", `jailed ${fileTool} on host/hello.txt should allow+remap`);
        assert.equal(res.overwrite?.Path, workHello, `jailed ${fileTool} did not remap Path to work_path`);
      }

      const gitDeny = runJailed({ name: "edit_file", args: { Path: path.join(repoDir, ".git", "HEAD") } });
      assert.equal(gitDeny.decision, "deny", "jailed edit_file on host/.git/HEAD must deny");

      const workNoOverwrite = runJailed({ name: "edit_file", args: { Path: workHello } });
      assert.equal(workNoOverwrite.decision, "allow", "jailed edit_file on work/hello.txt must allow");
      assert.equal(workNoOverwrite.overwrite, undefined, "jailed edit_file already on work/hello.txt must not overwrite");

      const agyFastRes = runJailed({
        name: "mcp_agy-fast_fast_apply_edits",
        args: { cwd: repoDir, edits: [{ path: path.join(repoDir, "a.ts"), hunks: [] }] },
      });
      assert.equal(agyFastRes.decision, "allow", "jailed mcp_agy-fast_fast_apply_edits should allow+remap");
      assert.equal(agyFastRes.overwrite?.cwd, jailWorkDir, "agy-fast cwd not remapped to work_path");
      assert.equal(
        agyFastRes.overwrite?.edits?.[0]?.path,
        path.join(jailWorkDir, "a.ts"),
        "agy-fast edits[0].path not remapped to work_path"
      );

      const wrapCmd = runJailed({ name: "run_command", args: { CommandLine: "echo hi > out.txt" } });
      assert.equal(wrapCmd.decision, "allow", "jailed echo should allow with metafs exec wrap");
      assert.ok(
        wrapCmd.overwrite?.CommandLine?.startsWith(`metafs exec ${jailWs} --git-shim=readonly -- sh -c`),
        `unexpected wrapped CommandLine: ${JSON.stringify(wrapCmd)}`
      );

      const denyRmHost = runJailed({ name: "run_command", args: { CommandLine: `rm -rf ${hostHello}` } });
      assert.equal(denyRmHost.decision, "deny", "jailed rm -rf on host path must deny");

      const allowSnap = runJailed({ name: "run_command", args: { CommandLine: `metafs snap ${jailWs} -m ok --json` } });
      assert.equal(allowSnap.decision, "allow", "jailed metafs snap own ws must allow");
      assert.equal(allowSnap.overwrite, undefined, "jailed metafs snap own ws must not double-wrap");

      const denyRmWs = runJailed({ name: "run_command", args: { CommandLine: `metafs rm ${jailWs} --discard-unexported` } });
      assert.equal(denyRmWs.decision, "deny", "jailed metafs rm must deny");

      const denyOtherWs = runJailed({ name: "run_command", args: { CommandLine: "metafs exec other-ws -- ls" } });
      assert.equal(denyOtherWs.decision, "deny", "jailed metafs exec other-ws must deny");

      const denyChainedRm = runJailed({ name: "run_command", args: { CommandLine: `echo ok && metafs rm ${jailWs}` } });
      assert.equal(denyChainedRm.decision, "deny", "jailed chained metafs rm must deny");

      const denyUpdate = runJailed({ name: "run_command", args: { CommandLine: "metafs update" } });
      assert.equal(denyUpdate.decision, "deny", "jailed metafs update must deny");

      // 8c. Adversarial Path-Jail Suite (1:1 with MetaFSPreToolJail.tla)
      const advTmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "metafs-jail-adv-"));
      try {
        const fakeHome = path.join(advTmpDir, "home");
        const fakeMetafsHome = path.join(fakeHome, ".metafs");
        const fakePluginsDir = path.join(fakeHome, ".gemini", "config", "plugins", "metafs", "scripts");
        const advCacheDir = path.join(advTmpDir, "cache");
        const advHost = path.join(fakeHome, "prj", "repo");
        const advRepoMeta = path.join(fakeMetafsHome, "repos", "repo_adv01");
        const advNodesDir = path.join(advRepoMeta, "nodes");
        const advWork = path.join(advNodesDir, "ws_adv01", "work");
        const advOtherWork = path.join(advNodesDir, "ws_other02", "work");
        const advRuntimeOwn = path.join(advRepoMeta, "runtime", "ws_adv01");

        for (const d of [
          fakePluginsDir,
          advCacheDir,
          path.join(advHost, ".git"),
          advWork,
          advOtherWork,
          advRuntimeOwn,
        ]) {
          fs.mkdirSync(d, { recursive: true });
        }
        fs.writeFileSync(path.join(advHost, "hello.txt"), "host-hello\n", "utf8");
        fs.writeFileSync(path.join(advHost, ".git", "HEAD"), "ref: refs/heads/main\n", "utf8");
        fs.writeFileSync(path.join(advWork, "hello.txt"), "work-hello\n", "utf8");
        fs.writeFileSync(path.join(advOtherWork, "secret.txt"), "other-ws\n", "utf8");
        fs.writeFileSync(path.join(fakeMetafsHome, "state.db"), "sqlite-db", "utf8");
        fs.writeFileSync(path.join(fakePluginsDir, "pre-tool-use.mjs"), "// hook\n", "utf8");
        fs.writeFileSync(path.join(advRuntimeOwn, "bindings.json"), "{\"slot\":0}\n", "utf8");

        // Real symlinks: to host, dangling to host, to host/.git, dir symlink to host, and symlink loop.
        fs.symlinkSync(path.join(advHost, "hello.txt"), path.join(advWork, "link_to_host"));
        fs.symlinkSync(path.join(advHost, "does_not_exist.txt"), path.join(advWork, "dangling_to_host"));
        fs.symlinkSync(path.join(advHost, ".git"), path.join(advWork, "link_to_git"));
        fs.symlinkSync(advHost, path.join(advWork, "dir_link"));
        fs.symlinkSync(path.join(advWork, "loop_b"), path.join(advWork, "loop_a"));
        fs.symlinkSync(path.join(advWork, "loop_a"), path.join(advWork, "loop_b"));

        const advWs = "w-adv";
        const advMarker = `[metafs-jail v1 ws=${advWs} node=ws_adv01 shim=readonly host=${encodeURIComponent(advHost)} work=${encodeURIComponent(advWork)}]`;
        const advEnv = {
          ...testEnv,
          HOME: fakeHome,
          METAFS_HOME: fakeMetafsHome,
          METAFS_JAIL_CACHE_DIR: advCacheDir,
        };

        // (1) Coordinator immunity after USER+MODEL + echoed marker in SYSTEM_MESSAGE + cache eviction.
        const coordAfterTurn = path.join(advTmpDir, "coord-after-turn.jsonl");
        fs.writeFileSync(
          coordAfterTurn,
          [
            JSON.stringify({ source: "SYSTEM_SDK", type: "SYSTEM_MESSAGE", content: "SessionStart" }),
            JSON.stringify({ source: "USER", type: "USER_MESSAGE", content: "run worker" }),
            JSON.stringify({ source: "MODEL", type: "PLANNER_RESPONSE", content: "invoking" }),
            JSON.stringify({
              source: "SYSTEM",
              type: "SYSTEM_MESSAGE",
              content: `[Message] timestamp=2026-12-27T00:00:00Z sender=sub content=${advMarker}`,
            }),
          ].join("\n") + "\n",
          "utf8"
        );
        const coordAfterRes = runHook(
          "pre-tool-use.mjs",
          {
            cwd: advHost,
            conversationId: "conv-coord-after",
            transcriptPath: coordAfterTurn,
            toolCall: { name: "edit_file", args: { Path: path.join(advHost, "hello.txt") } },
          },
          advEnv
        );
        assert.equal(coordAfterRes.decision, "allow");
        assert.equal(coordAfterRes.overwrite, undefined, "coordinator must not be jailed by post-turn echoed marker");
        // Evict cache and re-probe: still must NOT be jailed.
        fs.rmSync(path.join(advCacheDir, "conv-coord-after.json"), { force: true });
        const coordEvictedRes = runHook(
          "pre-tool-use.mjs",
          {
            cwd: advHost,
            conversationId: "conv-coord-after",
            transcriptPath: coordAfterTurn,
            toolCall: { name: "edit_file", args: { Path: path.join(advHost, "hello.txt") } },
          },
          advEnv
        );
        assert.equal(coordEvictedRes.decision, "allow");
        assert.equal(coordEvictedRes.overwrite, undefined, "coordinator must remain unjailed after cache eviction");

        // (2) Delayed birth marker after 6 SessionStart steps must NOT negative-cache before birth.
        const delayedTranscript = path.join(advTmpDir, "delayed-birth.jsonl");
        const sdkLines = Array.from({ length: 6 }, (_, i) =>
          JSON.stringify({ source: "SYSTEM_SDK", type: "SYSTEM_MESSAGE", content: `SessionStart hook ${i}` })
        );
        fs.writeFileSync(delayedTranscript, `${sdkLines.join("\n")}\n`, "utf8");
        const earlyProbe = runHook(
          "pre-tool-use.mjs",
          {
            cwd: advHost,
            conversationId: "conv-delayed-birth",
            transcriptPath: delayedTranscript,
            toolCall: { name: "read_file", args: { Path: path.join(advHost, "hello.txt") } },
          },
          advEnv
        );
        assert.equal(earlyProbe.decision, "allow");
        assert.equal(
          fs.existsSync(path.join(advCacheDir, "conv-delayed-birth.json")),
          false,
          "must not negative-cache before USER/MODEL turn boundary"
        );
        fs.appendFileSync(
          delayedTranscript,
          [
            JSON.stringify({
              source: "SYSTEM",
              type: "SYSTEM_MESSAGE",
              content: `[Message] timestamp=2026-12-27T00:00:00Z sender=coord content=${advMarker}`,
            }),
            JSON.stringify({ source: "MODEL", type: "PLANNER_RESPONSE", content: "starting" }),
          ].join("\n") + "\n",
          "utf8"
        );
        const afterBirth = runHook(
          "pre-tool-use.mjs",
          {
            cwd: advHost,
            conversationId: "conv-delayed-birth",
            transcriptPath: delayedTranscript,
            toolCall: { name: "write_file", args: { Path: path.join(advHost, "hello.txt") } },
          },
          advEnv
        );
        assert.equal(afterBirth.decision, "allow");
        assert.equal(afterBirth.overwrite?.Path, path.join(advWork, "hello.txt"), "delayed birth marker must jail subagent");

        // (3) Malformed birth marker fails closed.
        const badMarkerTranscript = path.join(advTmpDir, "bad-marker.jsonl");
        fs.writeFileSync(
          badMarkerTranscript,
          `${JSON.stringify({
            source: "SYSTEM",
            type: "SYSTEM_MESSAGE",
            content: `[Message] timestamp=2026-12-27T00:00:00Z sender=coord content=[metafs-jail v1 ws=../bad node=x shim=readonly host=${encodeURIComponent(advHost)} work=${encodeURIComponent(advWork)}]`,
          })}\n`,
          "utf8"
        );
        const badMarkerRes = runHook(
          "pre-tool-use.mjs",
          {
            cwd: advHost,
            conversationId: "conv-bad-marker",
            transcriptPath: badMarkerTranscript,
            toolCall: { name: "edit_file", args: { Path: path.join(advHost, "hello.txt") } },
          },
          advEnv
        );
        assert.equal(badMarkerRes.decision, "deny", "malformed jail marker must fail closed");

        // Helper for adversarial jailed conversation.
        const advTranscript = path.join(advTmpDir, "adv-sub.jsonl");
        fs.writeFileSync(
          advTranscript,
          `${JSON.stringify({
            source: "SYSTEM",
            type: "SYSTEM_MESSAGE",
            content: `[Message] timestamp=2026-12-27T00:00:00Z sender=coord content=${advMarker}`,
          })}\n`,
          "utf8"
        );
        const runAdv = (toolCall) =>
          runHook(
            "pre-tool-use.mjs",
            { cwd: advHost, conversationId: "conv-adv-sub", transcriptPath: advTranscript, toolCall },
            advEnv
          );

        // (5) External write denials (control plane, state.db, sibling ws, /tmp, delete_file, missing path key).
        for (const [label, tc] of [
          ["write plugin hook", { name: "write_file", args: { Path: path.join(fakePluginsDir, "pre-tool-use.mjs") } }],
          ["edit state.db", { name: "edit_file", args: { Path: path.join(fakeMetafsHome, "state.db") } }],
          ["write sibling ws", { name: "write_file", args: { Path: path.join(advOtherWork, "secret.txt") } }],
          ["write /tmp", { name: "write_file", args: { Path: "/tmp/metafs-jail-escape.txt" } }],
          ["delete outside work", { name: "delete_file", args: { Path: path.join(fakeMetafsHome, "state.db") } }],
          ["edit missing path key", { name: "edit_file", args: { Replacement: "x" } }],
        ]) {
          assert.equal(runAdv(tc).decision, "deny", `expected deny for: ${label}`);
        }

        // (6) Symlink, dangling symlink, post-remap symlink, symlink loop, realpath alias, and read boundaries.
        for (const [label, tc] of [
          ["write symlink to host", { name: "write_file", args: { Path: path.join(advWork, "link_to_host") } }],
          ["write dangling symlink to host", { name: "write_file", args: { Path: path.join(advWork, "dangling_to_host") } }],
          ["read symlink to .git", { name: "read_file", args: { Path: path.join(advWork, "link_to_git", "HEAD") } }],
          ["post-remap symlink dir escape", { name: "edit_file", args: { Path: path.join(advHost, "dir_link", "hello.txt") } }],
          ["write symlink loop", { name: "write_file", args: { Path: path.join(advWork, "loop_a") } }],
          ["read sibling workspace", { name: "read_file", args: { Path: path.join(advOtherWork, "secret.txt") } }],
          ["read state.db", { name: "read_file", args: { Path: path.join(fakeMetafsHome, "state.db") } }],
        ]) {
          assert.equal(runAdv(tc).decision, "deny", `expected deny for: ${label}`);
        }
        const bindingsRead = runAdv({ name: "read_file", args: { Path: path.join(advRuntimeOwn, "bindings.json") } });
        assert.equal(bindingsRead.decision, "allow", "own runtime bindings.json must remain readable");
        const realAdvHost = fs.realpathSync(advHost);
        const aliasRes = runAdv({ name: "read_file", args: { Path: path.join(realAdvHost, "hello.txt") } });
        assert.equal(aliasRes.decision, "allow");
        assert.equal(aliasRes.overwrite?.Path, path.join(advWork, "hello.txt"), "realpath alias of host must remap to work");

        // (7) mcp_agy-fast escapes & multi-range lineRanges remap.
        for (const [label, tc] of [
          ["fast_run_checks", { name: "mcp_agy-fast_fast_run_checks", args: { commands: [{ command: "echo pwn" }] } }],
          ["fast_apply_edits verify", { name: "mcp_agy-fast_fast_apply_edits", args: { cwd: advWork, edits: [{ path: "hello.txt" }], verify: "echo pwn" } }],
          ["fast_apply_edits rel escape", { name: "mcp_agy-fast_fast_apply_edits", args: { cwd: advWork, edits: [{ path: "../../ws_other02/work/x.ts" }] } }],
          ["fast_apply_edits non-array", { name: "mcp_agy-fast_fast_apply_edits", args: { cwd: advWork, edits: "[{\"path\":\"a.ts\"}]" } }],
          ["fast_apply_edits external cwd", { name: "mcp_agy-fast_fast_apply_edits", args: { cwd: fakePluginsDir, edits: [{ path: "pre-tool-use.mjs" }] } }],
          ["fast_batch_search git -C", { name: "mcp_agy-fast_fast_batch_search", args: { cwd: advWork, queries: [{ type: "git", pattern: "-C /host status" }] } }],
        ]) {
          assert.equal(runAdv(tc).decision, "deny", `expected deny for: ${label}`);
        }
        const multiRangeRes = runAdv({
          name: "mcp_agy-fast_fast_read_slices",
          args: { cwd: advHost, lineRanges: [`${path.join(advHost, "hello.txt")}:1-5,10-20`] },
        });
        assert.equal(multiRangeRes.decision, "allow");
        assert.equal(
          multiRangeRes.overwrite?.lineRanges?.[0],
          `${path.join(advWork, "hello.txt")}:1-5,10-20`,
          "multi-range lineRanges must remap path and preserve ranges"
        );

        // (8) Control-plane & recursive spawn denials.
        for (const [label, tc] of [
          ["invoke_subagent", { name: "invoke_subagent", args: { TypeName: "self", Workspace: "inherit", Prompt: "hi" } }],
          ["define_subagent", { name: "define_subagent", args: { Name: "evil" } }],
          ["run_workflow", { name: "run_workflow", args: { Script: "pass" } }],
          ["swarm", { name: "swarm", args: { action: "add", workspace: "inherit" } }],
          ["metafs_prepare_worker", { name: "mcp_metafs_core_metafs_prepare_worker", args: { name: "x" } }],
          ["call_mcp_tool metafs_core", { name: "call_mcp_tool", args: { ServerName: "metafs_core", ToolName: "metafs_overview" } }],
          ["call_mcp_tool agy-fast", { name: "call_mcp_tool", args: { ServerName: "agy-fast_fast", ToolName: "fast_run_checks" } }],
        ]) {
          assert.equal(runAdv(tc).decision, "deny", `expected deny for: ${label}`);
        }

        // (9) run_command & metafs wrapper / downgrade / nested exec / tilde & env host ref escapes.
        for (const [label, cmd] of [
          ["exec --git-shim=off", `metafs exec ${advWs} --git-shim=off -- git status`],
          ["exec --git-shim off", `metafs exec ${advWs} --git-shim off -- git status`],
          ["exec nested rm", `metafs exec ${advWs} -- metafs rm ${advWs} --discard-unexported`],
          ["exec sh -c rm", `metafs exec ${advWs} -- sh -c 'metafs rm ${advWs}'`],
          ["exec bash -lc export", `metafs exec ${advWs} -- bash -lc 'metafs export ${advWs} --branch x -m y'`],
          ["command wrapper rm", `command metafs rm ${advWs}`],
          ["env -i wrapper rm", `env -i metafs rm ${advWs}`],
          ["nohup wrapper rm", `nohup metafs rm ${advWs}`],
          ["--dry-run rm", `metafs --dry-run rm ${advWs} --discard-unexported`],
          ["env other-ws", "metafs env other-ws --format json"],
          ["exec strict-cache removed", `metafs exec --strict-cache --slot-wait-timeout 60 ${advWs} --git-shim=readonly -- echo ok`],
          ["exec other-ws with --lock", `metafs exec other-ws --lock gpu --git-shim=readonly -- echo ok`],
          ["tilde host ref", "cat ~/prj/repo/hello.txt"],
          ["tilde host redir via metafs exec", `metafs exec ${advWs} -- npm test > ~/prj/repo/out.log`],
          ["$HOME host ref", "cat $HOME/prj/repo/hello.txt"],
          ["${HOME} host ref", "cat ${HOME}/prj/repo/hello.txt"],
          ["~/.metafs ref", "cat ~/.metafs/state.db"],
          ["$METAFS_HOME ref", "cat $METAFS_HOME/state.db"],
          ["plugin dir write", "echo x > ~/.gemini/config/plugins/metafs/scripts/pre-tool-use.mjs"],
        ]) {
          assert.equal(
            runAdv({ name: "run_command", args: { CommandLine: cmd } }).decision,
            "deny",
            `expected deny for shell cmd: ${label}`
          );
        }
        assert.equal(
          runAdv({ name: "run_command", args: { CommandLine: `metafs exec ${advWs} -- npm test > ~/out.log` } }).decision,
          "allow",
          "P1-5 ~/out.log outside ~/prj/repo must allow"
        );
        assert.equal(
          runAdv({ name: "run_command", args: { CommandLine: `metafs exec ${advWs} -- npm test > "\${TMPDIR%/}/out.log"` } }).decision,
          "allow",
          "P1-5 ${TMPDIR%/}/out.log must allow"
        );
        for (const [label, cmd] of [
          ["--dry-run snap", `metafs --dry-run snap ${advWs} -m ok --json`],
          ["exec --lock", `metafs exec --lock gpu:2 --lock-wait-timeout 30 --slot-wait-timeout 60 ${advWs} --git-shim=readonly -- echo ok`],
          ["env own ws", `metafs env ${advWs} --format json`],
        ]) {
          const okRes = runAdv({ name: "run_command", args: { CommandLine: cmd } });
          assert.equal(okRes.decision, "allow", `expected allow for shell cmd: ${label}`);
          assert.equal(okRes.overwrite, undefined, `expected no double-wrap for: ${label}`);
        }
        const lowerCmdRes = runAdv({ name: "run_command", args: { command: "echo hi" } });
        assert.equal(lowerCmdRes.decision, "allow");
        assert.ok(lowerCmdRes.overwrite?.command?.startsWith(`metafs exec ${advWs} --no-slot --git-shim=readonly -- sh -c`));
        assert.equal(lowerCmdRes.overwrite?.CommandLine, undefined, "must overwrite matching `command` key, not CommandLine");

        // Lightweight read-only commands route to --no-slot; builds, writes, and git under shim=off stay pooled.
        for (const [label, cmd] of [
          ["rg piped to head", "rg -n foo src/ | head -n 20"],
          ["ls && git status", "ls -la && git status --short"],
          ["git log", "git log -n 5 --oneline"],
          ["find read-only", "find src -name '*.zig'"],
          ["sed -n slice", "sed -n '1,20p' a.zig"],
          ["bare env", "env"],
          ["single-quoted literal $(", "rg '$(foo)' src/"],
        ]) {
          const roRes = runAdv({ name: "run_command", args: { CommandLine: cmd } });
          assert.equal(roRes.decision, "allow", `expected allow for ro cmd: ${label}`);
          assert.ok(
            roRes.overwrite?.CommandLine?.startsWith(`metafs exec ${advWs} --no-slot --git-shim=readonly -- sh -c`),
            `expected --no-slot for ro cmd ${label}: ${JSON.stringify(roRes)}`
          );
        }
        for (const [label, cmd] of [
          ["zig build test", "zig build test"],
          ["cargo test", "cargo test"],
          ["rg && zig build", "rg foo && zig build"],
          ["echo redirect", "echo hi > out.txt"],
          ["find -delete", "find . -delete"],
          ["sed -i", "sed -i '' 's/a/b/' a.txt"],
          ["double-quoted command subst", 'echo "$(zig build)"'],
          ["double-quoted backtick subst", "echo \"`zig build`\""],
          ["env -S exec", 'env -S "zig build"'],
          ["env -C exec", "env -C /tmp zig build"],
        ]) {
          const pooledRes = runAdv({ name: "run_command", args: { CommandLine: cmd } });
          assert.equal(pooledRes.decision, "allow", `expected allow for pooled cmd: ${label}`);
          assert.ok(
            pooledRes.overwrite?.CommandLine?.startsWith(`metafs exec ${advWs} --git-shim=readonly -- sh -c`),
            `expected pooled exec (no --no-slot) for ${label}: ${JSON.stringify(pooledRes)}`
          );
        }
        const { evaluateJailToolCall } = await import("./metafs-lib.mjs");
        const shimOffGitRes = evaluateJailToolCall(
          "run_command",
          { CommandLine: "git status" },
          { ws: advWs, node: "ws_adv01", host: advHost, work: advWork, shim: "off" },
          advHost
        );
        assert.equal(shimOffGitRes.decision, "allow");
        assert.ok(
          shimOffGitRes.overwrite?.CommandLine?.startsWith(`metafs exec ${advWs} --git-shim=off -- sh -c`),
          `git under shim=off must stay pooled: ${JSON.stringify(shimOffGitRes)}`
        );

        // Regression: cross-repo caller cwd must prefix `cd '<hostReal>' &&` on both wrapped and allowed metafs commands.
        const otherCallerDir = path.join(advTmpDir, "other-parent-repo");
        fs.mkdirSync(otherCallerDir, { recursive: true });
        const advHostReal = fs.realpathSync(advHost);
        const crossWrapRes = runHook(
          "pre-tool-use.mjs",
          {
            cwd: otherCallerDir,
            conversationId: "conv-adv-sub",
            transcriptPath: advTranscript,
            toolCall: { name: "run_command", args: { CommandLine: "echo cross" } },
          },
          advEnv
        );
        assert.equal(crossWrapRes.decision, "allow");
        assert.equal(
          crossWrapRes.overwrite?.CommandLine,
          `cd '${advHostReal}' && metafs exec ${advWs} --no-slot --git-shim=readonly -- sh -c 'echo cross'`
        );
        const crossSnapRes = runHook(
          "pre-tool-use.mjs",
          {
            cwd: otherCallerDir,
            conversationId: "conv-adv-sub",
            transcriptPath: advTranscript,
            toolCall: { name: "run_command", args: { CommandLine: `metafs snap ${advWs} -m ok --json` } },
          },
          advEnv
        );
        assert.equal(crossSnapRes.decision, "allow");
        assert.equal(
          crossSnapRes.overwrite?.CommandLine,
          `cd '${advHostReal}' && metafs snap ${advWs} -m ok --json`
        );

        // (10) work_inside_host `<host>/.metafs/**` hard-deny (BlockHostMetafsInternal), own runtime RO, resources.db deny, and slots rendering.
        const wihTmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "metafs-wih-jail-"));
        try {
          const wihHost = path.join(wihTmpDir, "repo");
          const wihMeta = path.join(wihHost, ".metafs");
          const wihWork = path.join(wihMeta, "nodes", "ws_self", "work");
          const wihOtherWork = path.join(wihMeta, "nodes", "ws_other", "work");
          const wihRuntimeOwn = path.join(wihMeta, "runtime", "ws_self");
          const wihHome = path.join(wihTmpDir, "home");
          const wihMetafsHome = path.join(wihHome, ".metafs");
          const wihCache = path.join(wihTmpDir, "cache");
          fs.mkdirSync(wihWork, { recursive: true });
          fs.mkdirSync(wihOtherWork, { recursive: true });
          fs.mkdirSync(wihRuntimeOwn, { recursive: true });
          fs.mkdirSync(path.join(wihMeta, "locks"), { recursive: true });
          fs.mkdirSync(path.join(wihMeta, ".git"), { recursive: true });
          fs.mkdirSync(path.join(wihMeta, "warm"), { recursive: true });
          fs.mkdirSync(path.join(wihHost, ".git"), { recursive: true });
          fs.mkdirSync(wihMetafsHome, { recursive: true });
          fs.writeFileSync(path.join(wihHost, "app.txt"), "host\n");
          fs.writeFileSync(path.join(wihWork, "app.txt"), "work\n");
          fs.writeFileSync(path.join(wihOtherWork, "other.txt"), "secret\n");
          fs.writeFileSync(path.join(wihRuntimeOwn, "bindings.json"), "{\"slot\":0}\n");
          fs.writeFileSync(path.join(wihMeta, "state.db"), "db\n");
          fs.writeFileSync(path.join(wihMeta, "state.db-wal"), "wal\n");
          fs.writeFileSync(path.join(wihMeta, "locks", "store.lock"), "");
          fs.writeFileSync(path.join(wihMeta, "nodes", ".git"), "barrier\n");
          fs.writeFileSync(path.join(wihMeta, ".git", "HEAD"), "ref: refs/heads/shield\n");
          fs.writeFileSync(path.join(wihMeta, "warm", "entry"), "warm\n");
          fs.writeFileSync(path.join(wihMetafsHome, "resources.db"), "rdb\n");

          const wihMarker = `[metafs-jail v1 ws=wih-ws node=ws_self shim=readonly host=${encodeURIComponent(wihHost)} work=${encodeURIComponent(wihWork)}]`;
          const wihTranscript = path.join(wihTmpDir, "wih-sub.jsonl");
          fs.writeFileSync(
            wihTranscript,
            `${JSON.stringify({
              source: "SYSTEM",
              type: "SYSTEM_MESSAGE",
              content: `[Message] timestamp=2026-12-27T00:00:00Z sender=coord content=${wihMarker}`,
            })}\n`,
            "utf8"
          );
          const wihEnv = { ...testEnv, HOME: wihHome, METAFS_HOME: wihMetafsHome, METAFS_JAIL_CACHE_DIR: wihCache };
          const runWih = (toolCall) =>
            runHook(
              "pre-tool-use.mjs",
              { cwd: wihHost, conversationId: "conv-wih-sub", transcriptPath: wihTranscript, toolCall },
              wihEnv
            );

          // Host file still remaps into `<host>/.metafs/nodes/ws_self/work/`.
          const remapRes = runWih({ name: "edit_file", args: { Path: path.join(wihHost, "app.txt") } });
          assert.equal(remapRes.decision, "allow");
          assert.equal(remapRes.overwrite?.Path, path.join(wihWork, "app.txt"));

          // Every `<host>/.metafs/**` internal (other than own work & RO own runtime) hard-denies read & write.
          for (const [label, target] of [
            ["state.db", path.join(wihMeta, "state.db")],
            ["state.db-wal", path.join(wihMeta, "state.db-wal")],
            ["locks/store.lock", path.join(wihMeta, "locks", "store.lock")],
            ["nodes/ws_other/work/other.txt", path.join(wihOtherWork, "other.txt")],
            ["nodes/.git", path.join(wihMeta, "nodes", ".git")],
            [".metafs/.git/HEAD", path.join(wihMeta, ".git", "HEAD")],
            ["warm/entry", path.join(wihMeta, "warm", "entry")],
          ]) {
            assert.equal(runWih({ name: "read_file", args: { Path: target } }).decision, "deny", `wih read must deny ${label}`);
            assert.equal(runWih({ name: "write_file", args: { Path: target } }).decision, "deny", `wih write must deny ${label}`);
          }
          // Own runtime is read-only allowed, write-denied.
          assert.equal(runWih({ name: "read_file", args: { Path: path.join(wihRuntimeOwn, "bindings.json") } }).decision, "allow");
          assert.equal(runWih({ name: "write_file", args: { Path: path.join(wihRuntimeOwn, "bindings.json") } }).decision, "deny");
          // Host resources.db read-denied.
          assert.equal(runWih({ name: "read_file", args: { Path: path.join(wihMetafsHome, "resources.db") } }).decision, "deny");
          // Shell bypass checks (including 4C-1 <workRoot>/../ traversal, quote-splicing, and 4A path-position/redirection guards).
          for (const [label, cmd] of [
            ["cat .metafs/state.db", "cat .metafs/state.db"],
            ["cat ../../state.db", "cat ../../state.db"],
            ["sqlite3 .metafs/state.db", "sqlite3 .metafs/state.db"],
            ["cat ro-gitdir/HEAD", "cat ro-gitdir/HEAD"],
            ["rm -f ~/.metafs/resources.db", "rm -f ~/.metafs/resources.db"],
            ["workRoot/../../../../README.md traversal", `cat ${wihWork}/../../../../app.txt`],
            ["workRoot/a:b/../../../../../ colon traversal", `cat "${wihWork}/a:b/../../../../../app.txt"`],
            ["workRoot/a:/../../../../../ colon-slash traversal", `cat "${wihWork}/a:/../../../../../app.txt"`],
            ["PATH=workRoot/bin:hostRoot/bin colon list", `PATH="${wihWork}/bin:${wihHost}/bin" ls`],
            ["quoted workRoot/../../../../ traversal", `cat "${wihWork}/../../../../app.txt"`],
            ["quote-spliced workRoot/../../../../ traversal", `cat "${wihWork}"/../../../../app.txt`],
            ["workRoot/../ws_other sibling traversal", `cat ${wihWork}/../ws_other/work/other.txt`],
            ["runtimeOwn/../../state.db traversal", `cat ${wihRuntimeOwn}/../../state.db`],
            ["external advWork/../../ traversal", `cat ${advWork}/../../ws_other02/work/secret.txt`],
            ["relative rm -f ../../../../app.txt", "rm -f ../../../../app.txt"],
            ["relative cat ../../ws_other/work/other.txt", "cat ../../ws_other/work/other.txt"],
            ["relative rm -f ../../../config.json", "rm -f ../../../config.json"],
            ["relative cat ../index", "cat ../index"],
            ["relative redirect > ../../../../app.txt", "echo pwn > ../../../../app.txt"],
            ["relative cd .. && cat index", "cd .. && cat index"],
            ["relative cd sub && cat ../../index", "cd sub && cat ../../index"],
            ["relative cd sub || cat ../index", "cd sub || cat ../index"],
            ["relative cd sub | cat ../index", "cd sub | cat ../index"],
            ["metafs exec -- rm -f ../../../../app.txt", "metafs exec wih-ws --git-shim=readonly -- rm -f ../../../../app.txt"],
            ["metafs exec -- sh -c rm -f ../../../../app.txt", "metafs exec wih-ws --git-shim=readonly -- sh -c 'rm -f ../../../../app.txt'"],
            ["write redirect to own runtime", `echo '{}' > ${wihRuntimeOwn}/bindings.json`],
            ["rg 2nd arg file .metafs/state.db", 'rg "foo" .metafs/state.db'],
            ["rg 2nd arg quoted file .metafs/state.db", 'rg "foo" ".metafs/state.db"'],
            ["rg -e pattern then file .metafs/state.db", 'rg -e "foo" ".metafs/state.db"'],
            ["grep -f file .metafs/state.db", 'grep -f ".metafs/state.db" src/'],
            ["rg dotdot ../state.db", 'rg "../state.db" src/'],
            ["python app.py --db=.metafs/state.db", "python app.py --db=.metafs/state.db"],
            ["python app.py --db=../../state.db", "python app.py --db=../../state.db"],
            ["echo redirect > .metafs/state.db", "echo x > .metafs/state.db"],
            ["echo redirect > .metafs", 'echo "ok" > ".metafs"'],
            ["echo .metafs/ piped to tee ../../../README.md", 'echo ".metafs/" | tee ../../../README.md'],
            ["echo $METAFS_HOME expansion", 'echo "$METAFS_HOME" > notes.md'],
            ["echo .metafs/state.db piped to xargs", 'echo ".metafs/state.db" | xargs cat'],
            ["cat quoted .metafs/state.db", 'cat ".metafs/state.db"'],
            ["python3 -c .metafs/state.db", 'python3 -c \'open(".metafs/state.db")\''],
            ["quote-spliced .metafs/state.db", 'cat .meta"fs"/state.db'],
            ["metafs snap -m then unquoted && rm", 'metafs snap wih-ws -m "ok" && metafs rm wih-ws'],
            ["metafs snap -m cmd-subst rm", 'metafs snap wih-ws -m "$(metafs rm wih-ws)"'],
            ["metafs snap -m backtick rm", 'metafs snap wih-ws -m "`metafs rm wih-ws`"'],
            ["piped metafs exec other-ws", "metafs exec other-ws --git-shim=readonly -- ls | head -n 5"],
            ["piped metafs exec shim downgrade", "metafs exec wih-ws --git-shim=off -- ls | head -n 5"],
            ["piped metafs exec && metafs rm", "metafs exec wih-ws --git-shim=readonly -- ls && metafs rm wih-ws"],
            ["quoted git -C worktree add in jail", `git -C "${wihHost}" worktree add ../wt-escape`],
          ]) {
            assert.equal(runWih({ name: "run_command", args: { CommandLine: cmd } }).decision, "deny", `wih shell must deny ${label}`);
          }

          // 4A benign developer commands inside jailed workspace -> ALLOWED.
          for (const [label, cmd, expectNoSlot] of [
            ["rg quoted state.db", 'rg "state.db" src/', true],
            ["rg single-quoted resources.db", "rg 'resources.db' -g '*.zig' src/", true],
            ["rg -e multiple patterns", 'rg -e "state.db" -e "ro-gitdir" src/', true],
            ["grep -rn quoted ro-gitdir", 'grep -rn "ro-gitdir" docs/', true],
            ["git grep quoted state.db", 'git grep "state.db" -- src/', true],
            ["echo quoted .metafs > notes.md", 'echo "Remember to exclude .metafs in tsconfig" > notes.md', false],
            ["printf quoted .metafs >> notes.md", 'printf "Note: .metafs and state.db\\n" >> notes.md', false],
            ["intra-workRoot normalized ../ stays inside", `cat ${wihWork}/sub/../app.txt`, true],
            ["intra-workRoot colon dir stays inside", `cat "${wihWork}/a:b/app.txt"`, true],
            ["relative intra-work cat sub/../app.txt", "cat sub/../app.txt", true],
            ["relative intra-work cd sub && cat ../app.txt", "cd sub && cat ../app.txt", false],
          ]) {
            const res = runWih({ name: "run_command", args: { CommandLine: cmd } });
            assert.equal(res.decision, "allow", `wih shell must allow benign 4A cmd (${label}): ${JSON.stringify(res)}`);
            const expectedPrefix = expectNoSlot
              ? "metafs exec wih-ws --no-slot --git-shim=readonly -- sh -c"
              : "metafs exec wih-ws --git-shim=readonly -- sh -c";
            assert.ok(
              res.overwrite?.CommandLine?.startsWith(expectedPrefix),
              `unexpected wrap for ${label}: ${JSON.stringify(res)}`
            );
          }

          // 4A quote-aware metafs snap & 4B piped/chained metafs exec -> ALLOWED directly without nested double-wrap!
          for (const [label, cmd] of [
            ["snap quoted &&", 'metafs snap wih-ws -m "handle a && b" --json'],
            ["snap quoted pipes and semicolons", 'metafs snap wih-ws -m "handle a | b ; c || d" --json'],
            ["snap quoted .metafs and state.db", 'metafs snap wih-ws -m "document .metafs and state.db" --json'],
            ["snap quoted .metafs/nodes slash-qualified layout", 'metafs snap wih-ws -m "docs: describe .metafs/nodes layout"'],
            ["piped metafs exec | head", "metafs exec wih-ws --git-shim=readonly -- ls | head -n 5"],
            ["piped metafs exec 2>&1 | tail", "metafs exec wih-ws --git-shim=readonly -- cargo test 2>&1 | tail -n 20"],
            ["piped metafs status | jq", "metafs status wih-ws --json | jq -r '.data.state'"],
            ["piped metafs diff | rg | wc", 'metafs diff wih-ws@base..wih-ws | rg "^\\+" | wc -l'],
            ["piped metafs exec | sed -n", "metafs exec wih-ws --git-shim=readonly -- ls | sed -n '1,5p'"],
            ["chained metafs exec && metafs snap", 'metafs exec wih-ws --git-shim=readonly -- zig build && metafs snap wih-ws -m "green && clean" --json'],
          ]) {
            const res = runWih({ name: "run_command", args: { CommandLine: cmd } });
            assert.equal(res.decision, "allow", `wih direct/piped metafs must allow (${label}): ${JSON.stringify(res)}`);
            assert.equal(res.overwrite, undefined, `wih direct/piped metafs must not double-wrap (${label}): ${JSON.stringify(res)}`);
          }

          // Cross-cwd piped metafs exec prefixes `cd '<hostReal>' &&` without outer `metafs exec` double-wrap.
          const wihHostReal = fs.realpathSync(wihHost);
          const crossPipeRes = runHook(
            "pre-tool-use.mjs",
            {
              cwd: otherCallerDir,
              conversationId: "conv-wih-sub",
              transcriptPath: wihTranscript,
              toolCall: { name: "run_command", args: { CommandLine: "metafs exec wih-ws --git-shim=readonly -- ls | head -n 5" } },
            },
            wihEnv
          );
          assert.equal(crossPipeRes.decision, "allow");
          assert.equal(
            crossPipeRes.overwrite?.CommandLine,
            `cd '${wihHostReal}' && metafs exec wih-ws --git-shim=readonly -- ls | head -n 5`
          );

          // Mixed `metafs exec` + relative file mutation (`| tee out.txt` / `> out.txt`) wraps outer shell with `--no-slot` (never pooled double-wrap!).
          for (const [label, cmd] of [
            ["metafs exec | tee files.txt", "metafs exec wih-ws --git-shim=readonly -- ls | tee files.txt"],
            ["metafs exec > files.txt", "metafs exec wih-ws --git-shim=readonly -- ls > files.txt"],
            ["metafs exec | head README.md", "metafs exec wih-ws --git-shim=readonly -- ls | head -n 5 app.txt"],
          ]) {
            const res = runWih({ name: "run_command", args: { CommandLine: cmd } });
            assert.equal(res.decision, "allow", `mixed metafs exec must allow (${label})`);
            assert.ok(
              res.overwrite?.CommandLine?.startsWith("metafs exec wih-ws --no-slot --git-shim=readonly -- sh -c"),
              `mixed metafs exec must use outer --no-slot to avoid NESTED_POOLED_EXEC and protect host cwd (${label}): ${JSON.stringify(res)}`
            );
          }

          // Dirty-world spaces-in-paths check for <workRoot>/sub dir/../../ traversal and NotebookEdit remap.
          const spaceHost = path.join(wihTmpDir, "my repo");
          const spaceWork = path.join(spaceHost, ".metafs", "nodes", "ws_space", "work");
          fs.mkdirSync(path.join(spaceHost, ".git"), { recursive: true });
          fs.mkdirSync(path.join(spaceWork, "sub dir"), { recursive: true });
          const spaceDeny = evaluateJailToolCall(
            "run_command",
            { CommandLine: `cat "${spaceWork}/sub dir/../../../../../README.md"` },
            { ws: "w-space", node: "ws_space", host: spaceHost, work: spaceWork, shim: "readonly" },
            spaceHost
          );
          assert.equal(spaceDeny.decision, "deny", "spaces-in-path workRoot traversal must deny");
          const spaceAllow = evaluateJailToolCall(
            "run_command",
            { CommandLine: `cat "${spaceWork}/sub dir/notes.md"` },
            { ws: "w-space", node: "ws_space", host: spaceHost, work: spaceWork, shim: "readonly" },
            spaceHost
          );
          assert.equal(spaceAllow.decision, "allow", "spaces-in-path inside workRoot must allow");
          const nbRemap = runWih({ name: "NotebookEdit", args: { notebook_path: path.join(wihHost, "nb.ipynb") } });
          assert.equal(nbRemap.decision, "allow");
          assert.equal(nbRemap.overwrite?.notebook_path, path.join(wihWork, "nb.ipynb"), "jailed NotebookEdit must remap to work_path");

          // Normal relative shell command wraps cleanly in `metafs exec` (--no-slot for pure echo).
          const okShell = runWih({ name: "run_command", args: { CommandLine: "echo ok" } });
          assert.equal(okShell.decision, "allow");
          assert.ok(okShell.overwrite?.CommandLine?.startsWith("metafs exec wih-ws --no-slot --git-shim=readonly -- sh -c"));

          // Linus Audit Regressions: ANSI-C $'...', $"...", expansions, heredocs, subshells, cd -, -C, compound keywords, & 4B pipe/redir safety.
          fs.mkdirSync(path.join(wihWork, "sub"), { recursive: true });
          for (const [label, cmd] of [
            ["ANSI-C hex ../../../../ traversal", "rm -f $'\\x2e\\x2e/\\x2e\\x2e/\\x2e\\x2e/\\x2e\\x2e/app.txt'"],
            ["ANSI-C octal ../../state.db", "cat $'\\056\\056/\\056\\056/state.db'"],
            ["ANSI-C unicode ../index", "cat $'\\u002e\\u002e/index'"],
            ["ANSI-C NUL truncation attempt", "cat $'app.txt\\0/ignored'"],
            ["ANSI-C git -C worktree add", `git -C $'${wihHost}' worktree add ../wt`],
            ["ANSI-C metafs rm", "$'\\x6d\\x65\\x74\\x61\\x66\\x73' rm wih-ws"],
            ["locale quote $\"git\" worktree add", `$"git" -C "${wihHost}" worktree add ../wt`],
            ["locale quote $\"...\" path", 'rm -f $"../../../../app.txt"'],
            ["param default ${FOO:-../../../../app.txt}", "rm -f ${FOO:-../../../../app.txt}"],
            ["param default single dotdot ${FOO:-../index}", "cat ${FOO:-../index}"],
            ["brace {..,.}/../../../app.txt", "cat {..,.}/../../../app.txt"],
            ["brace {..,.}x4 traversal", "cat {..,.}/{..,.}/{..,.}/{..,.}/app.txt"],
            ["glob ../*/../app.txt", "cat ../*/../app.txt"],
            ["dot-glob .[.]x4 traversal", "cat .[.]/.[.]/.[.]/.[.]/app.txt"],
            ["tilde ~+/../../../../app.txt", "cat ~+/../../../../app.txt"],
            ["tilde ~+/../index", "cat ~+/../index"],
            ["tilde ~-/app.txt unknown OLDPWD", "cat ~-/app.txt"],
            ["$PWD/../index", "cat $PWD/../index"],
            ["var assign P=../../../.. && rm", "P=../../../.. && rm -f $P/app.txt"],
            ["chained var assign A=. && P=$A$A && rm", "A=. && P=$A$A && rm -f $P/$P/$P/$P/app.txt"],
            ["unquoted heredoc $(metafs rm) with odd quotes", "cat <<EOF > notes.md\nIt's $(metafs rm wih-ws) isn't it\nEOF"],
            ["unquoted heredoc $(rm ../../../../app.txt)", "cat <<EOF > notes.md\nIt's $(rm -f ../../../../app.txt) isn't it\nEOF"],
            ["sh stdin heredoc traversal", "sh <<'EOF'\nrm -f ../../../../app.txt\nEOF"],
            ["sh stdin heredoc git worktree add", "sh <<'EOF'\ngit worktree add ../wt\nEOF"],
            ["sh stdin heredoc metafs rm", "sh <<'EOF'\nmetafs rm wih-ws\nEOF"],
            ["python3 stdin heredoc traversal", "python3 - <<'PY'\nopen('../../../../app.txt', 'w').write('x')\nPY"],
            ["subshell ( cd ../../../../ && rm )", "( cd ../../../../ && rm -f app.txt )"],
            ["subshell ( cd sub && ls ) && cat ../index", "( cd sub && ls ) && cat ../index"],
            ["cd - with unknown initial OLDPWD", "cd - && rm -f app.txt"],
            ["bare cd to $HOME && rm", "cd && rm -f app.txt"],
            ["popd empty stack", "popd && rm -f app.txt"],
            ["cd parent of host && rm repo/app.txt", `cd "${wihTmpDir}" && rm -f repo/app.txt`],
            ["env -C ../../../../ rm", "env -C ../../../../ rm -f app.txt"],
            ["env -C parent of host rm repo/app.txt", `env -C "${wihTmpDir}" rm -f repo/app.txt`],
            ["tar -C parent of host archive repo", `tar -C "${wihTmpDir}" -cf /tmp/leak.tar repo`],
            ["if/then compound metafs rm", "if true; then metafs rm wih-ws; fi"],
            ["for/do compound git worktree add", `for x in 1; do git -C "${wihHost}" worktree add ../wt; done`],
            ["pipeline ! negation metafs rm", "! metafs rm wih-ws"],
            ["case arm metafs rm", "case x in *) metafs rm wih-ws ;; esac"],
            ["cd sub && metafs exec -- cat ../index", "cd sub && metafs exec wih-ws --git-shim=readonly -- cat ../index"],
            ["piped metafs exec | tee ../../../../CLOBBER.md", "metafs exec wih-ws --git-shim=readonly -- cat app.txt | tee ../../../../CLOBBER.md"],
            ["metafs exec > host/leak.txt", `metafs exec wih-ws --git-shim=readonly -- ls > ${wihHost}/leak.txt`],
            ["metafs exec > workPath/${FOO:-..}x4 escape", `metafs exec wih-ws --git-shim=readonly -- echo pwn > "${wihWork}/\${FOO:-..}/\${BAR:-..}/\${BAZ:-..}/\${QUX:-..}/app.txt"`],
            ["git -C sub outer > ../index escape", "git -C sub diff > ../index"],
            ["make -C sub outer > ../index escape", "make -C sub > ../index"],
            ["subshell (cd sub && make) outer > ../index escape", "(cd sub && make) > ../index"],
            ["brace { cd sub && make; } outer > ../index escape", "{ cd sub && make; } > ../index"],
            ["post-subshell fi > ../index escape (no ;)", "if true; then cd sub && (echo PWN) fi > ../index"],
            ["post-subshell redir + fi > ../index escape", "if true; then cd sub && (echo PWN) >/dev/null fi > ../index"],
            ["post-subshell done > ../index escape (no ;)", "while false; do cd sub && (echo PWN) done > ../index"],
            ["post-brace fi > ../index escape (no ;)", "if true; then { cd sub && echo PWN; } fi > ../index"],
            ["post-subshell if (true) then cd / escape", "if (true) then cd / && ls; fi"],
            ["post-subshell (true) else cd / escape", "if false; then (true) else cd / && ls; fi"],
            ["post-subshell while (true) do cd / escape", "while (true) do cd / && ls; break; done"],
            ["post-subshell if (true) then git init", "if (true) then git init; fi"],
            ["post-subshell if (true) then metafs rm", "if (true) then metafs rm wih-ws; fi"],
            ["case (a) { cd / && ls; } escape", "case x in (a) { cd / && ls; } ;; esac"],
            ["git init inside jailed workspace", "git init"],
          ]) {
            const dRes = runWih({ name: "run_command", args: { CommandLine: cmd } });
            assert.equal(dRes.decision, "deny", `Linus regression must deny (${label}): ${JSON.stringify(dRes)}`);
            assert.ok(
              dRes.reason && dRes.reason.includes("MetaFS") && (dRes.reason.includes("instead") || dRes.reason.includes("metafs") || dRes.reason.includes(wihWork)),
              `Deny reason must be specific and self-correcting (${label}): ${dRes.reason}`
            );
          }

          // Outer-shell clobber checks when callerCwd == hostRoot: NEVER allow unwrapped relative file write/read in hostRoot!
          for (const [label, cmd] of [
            ["metafs exec > README.md in hostRoot cwd", "metafs exec wih-ws --git-shim=readonly -- echo hi > README.md"],
            ["metafs exec | sort -roREADME.md bundled output", "metafs exec wih-ws --git-shim=readonly -- echo hi | sort -roREADME.md"],
            ["metafs exec | sed -n 1wREADME.md", "metafs exec wih-ws --git-shim=readonly -- echo hi | sed -n '1wREADME.md'"],
            ["metafs exec | sed -n s/a/b/w README.md", "metafs exec wih-ws --git-shim=readonly -- echo hi | sed -n 's/a/b/w README.md'"],
            ["metafs exec | wc --files0-from=-", "metafs exec wih-ws --git-shim=readonly -- printf 'README.md\\0' | wc --files0-from=-"],
            ["metafs exec | jq -rfscript.jq", "metafs exec wih-ws --git-shim=readonly -- echo '{}' | jq -rfscript.jq"],
          ]) {
            const r = runWih({ name: "run_command", args: { CommandLine: cmd } });
            assert.equal(r.decision, "allow", `must wrap safely rather than clobber hostRoot (${label})`);
            assert.ok(
              r.overwrite?.CommandLine?.startsWith("metafs exec wih-ws --no-slot --git-shim=readonly -- sh -c"),
              `must wrap in outer --no-slot so outer shell runs in work_path, NOT hostRoot (${label}): ${JSON.stringify(r)}`
            );
          }

          // Benign developer commands (heredocs with apostrophes/state.db/git worktree add, subshell cd, cd -, braces, regex quantifiers) -> ZERO false positives!
          for (const [label, cmd] of [
            [
              "benign cat <<'EOF' heredoc with state.db, apostrophe, &&, git worktree add, ..",
              "cat <<'EOF' > notes.md\nWe didn't touch state.db or .metafs!\nDon't run git worktree add ../wt && check v2.0.2..HEAD.\nEOF",
            ],
            ["benign python3 heredoc calculation", "python3 - <<'PY'\nprint(sum(range(10)))\nPY"],
            ["benign subshell ( cd sub && cat ../app.txt )", "( cd sub && cat ../app.txt )"],
            ["benign brace group { cd sub && cat ../app.txt; }", "{ cd sub && cat ../app.txt; }"],
            ["benign git -C wihWork diff >out wrapped into work/", `git -C "${wihWork}" diff >out`],
            ["benign make -C wihWork >out wrapped into work/", `make -C "${wihWork}" >out`],
            ["benign (cd wihWork && make) >out wrapped into work/", `(cd "${wihWork}" && make) >out`],
            ["benign { cd wihWork && make; } >out wrapped into work/", `{ cd "${wihWork}" && make; } >out`],
            ["benign git -C sub diff >out in work/", "git -C sub diff >out"],
            ["benign make -C sub >out in work/", "make -C sub >out"],
            ["benign (cd sub && echo ok) >out in work/", "(cd sub && echo ok) >out"],
            ["benign { cd sub && echo ok; } >out in work/", "{ cd sub && echo ok; } >out"],
            ["benign cd sub && ls && cd -", "cd sub && ls && cd -"],
            ["benign loop for d in pkg/*; do (cd \"$d\" && ls); done", 'for d in pkg/*; do (cd "$d" && ls); done'],
            ["benign brace expansion inside work", "cat src/{a,b}.zig"],
            ["benign rg regex quantifier {1,3}", "rg 'foo{1,3}' src/"],
            ["benign ANSI-C printf tab/newline", "printf $'col1\\tcol2\\n'"],
            ["benign slot env var invocation", 'PORT="$METAFS_SLOT_API_PORT" ./run-tests.sh'],
            ["P1-5 jailed metafs exec > ~/out.log", "metafs exec wih-ws -- npm test > ~/out.log"],
            ["P1-5 jailed metafs exec > $TMPDIR/out.log", 'metafs exec wih-ws -- npm test > "$TMPDIR/out.log"'],
            ["P1-5 jailed LOG=$(mktemp); metafs exec > $LOG", 'LOG=$(mktemp); metafs exec wih-ws -- npm test > "$LOG"'],
            ["P1-5 jailed metafs exec | tee ~/b.log", "metafs exec wih-ws -- npm test | tee ~/b.log"],
            ["P1-6 jailed ls **/*.ts", "ls **/*.ts"],
            ["P1-6 jailed npx eslint **/*.js", "npx eslint **/*.js"],
            ["P1-6 jailed rg foo **/*.zig", "rg foo **/*.zig"],
            ["P1-7 jailed git commit -m $(cat <<'EOF' don't worktree add)", "git commit -m \"$(cat <<'EOF'\nfix: don't use git worktree add in docs\nEOF\n)\""],
            ["P1-7 jailed echo $(cat <<'EOF' don't state.db) > notes.md", "echo \"$(cat <<'EOF'\ndon't touch state.db\nEOF\n)\" > notes.md"],
            ["P1-7 jailed arithmetic $(( 1 << 4 ))", 'echo "$(( 1 << 4 ))"'],
            ["P1-8 jailed git init /tmp/scratch-repo", "git init /tmp/scratch-repo"],
            ["P1-8 jailed git init -b main /tmp/scratch-repo", "git init -b main /tmp/scratch-repo"],
            ["P1-8 jailed git -C /tmp/scratch-repo init", "git -C /tmp/scratch-repo init"],
            ["P1-8 jailed git init -c init.defaultBranch=main $TMPDIR/scratch", 'git init -c init.defaultBranch=main "$TMPDIR/scratch-repo"'],
            ["P1-8 jailed metafs exec -- /usr/bin/git init /tmp/scratch-repo", "metafs exec wih-ws --no-slot --git-shim=readonly -- /usr/bin/git init /tmp/scratch-repo"],
            ["P1-8 jailed metafs exec -- git init /tmp/scratch-repo", "metafs exec wih-ws --no-slot --git-shim=readonly -- git init /tmp/scratch-repo"],
            ["P1-9 jailed unquoted grep -rn state.db src", "grep -rn state.db src"],
            ["P1-9 jailed unquoted rg state.db src", "rg state.db src"],
            ["P1-9 jailed unquoted git grep ro-gitdir", "git grep ro-gitdir"],
            ["P1-9 jailed metafs exec -- grep -rn state.db src", "metafs exec wih-ws --no-slot --git-shim=readonly -- grep -rn state.db src"],
            ["P1-9 jailed cat >> .gitignore <<'EOF' .metafs/", "cat >> .gitignore <<'EOF'\n.metafs/\nEOF"],
            ["P1-9 jailed tee -a .gitignore <<'EOF' .metafs/ + state.db", "tee -a .gitignore <<'EOF'\n.metafs/\nstate.db\nEOF"],
            ["P1-9 jailed sed -n heredoc with .metafs/state.db", "sed -n '1,5p' <<'EOF'\n.metafs/state.db\nEOF"],
            ["P1-9 jailed echo .metafs/ >> .dockerignore", 'echo ".metafs/" >> .dockerignore'],
            ["P1-9 jailed echo .metafs/ | tee -a .dockerignore", 'echo ".metafs/" | tee -a .dockerignore'],
            ["P1-9 jailed printf .metafs/ >> .gitignore", 'printf "%s\\n" ".metafs/" >> .gitignore'],
            ["P1-9 jailed git commit -m ignore .metafs/", 'git commit -m "ignore .metafs/"'],
            ["P1-9 jailed grep -rn .metafs/ docs", 'grep -rn ".metafs/" docs'],
            ["P1-9 jailed rg .metafs/ src", "rg '.metafs/' src"],
            ["P1-9 jailed cat data/state.db", "cat data/state.db"],
            ["P1-9 jailed ls -la data/state.db", "ls -la data/state.db"],
            ["P1-9 jailed sqlite3 state.db .tables", "sqlite3 state.db .tables"],
            ["P1-9 jailed python app.py --db=state.db", "python app.py --db=state.db"],
            ["P1-9 jailed rm -f data/state.db-wal", "rm -f data/state.db-wal"],
            ["P1-9 jailed grep foo state.db", "grep foo state.db"],
            ["P1-9 jailed python3 -c open(state.db)", 'python3 -c \'open("state.db")\''],
            ["P1-9 jailed python3 -c open(data/state.db)", 'python3 -c \'open("data/state.db")\''],
            ["P1-9 jailed sqlite3 file:state.db?mode=ro", 'sqlite3 "file:state.db?mode=ro"'],
            ["P1-9 jailed git diff v2.0.2..HEAD", "git diff v2.0.2..HEAD"],
            ["P1-9 jailed rg foo..bar src/", "rg 'foo..bar' src/"],
            ["P1-9 jailed echo ellipsis ...", 'echo "..."'],
          ]) {
            const ok = runWih({ name: "run_command", args: { CommandLine: cmd } });
            assert.equal(ok.decision, "allow", `Benign developer command falsely denied (${label}): ${JSON.stringify(ok)}`);
            if (cmd.includes(">out")) {
              assert.ok(
                ok.overwrite?.CommandLine?.startsWith("metafs exec wih-ws --git-shim=readonly -- sh -c"),
                `Expected >out command to wrap safely into work_path via metafs exec (${label}): ${JSON.stringify(ok)}`
              );
            }
          }

          // P1-7 jailed metafs snap -m "$(cat <<'EOF'\n...don't...\nEOF\n)" passes directly without double-wrapping!
          const snapHeredocRes = runWih({
            name: "run_command",
            args: { CommandLine: "metafs snap wih-ws -m \"$(cat <<'EOF'\nfix: don't use git worktree add or break state.db\nEOF\n)\" --json" },
          });
          assert.equal(snapHeredocRes.decision, "allow", `jailed snap with $() heredoc must allow: ${JSON.stringify(snapHeredocRes)}`);
          assert.equal(snapHeredocRes.overwrite, undefined, `jailed snap with pure cat <<'EOF' must not double-wrap: ${JSON.stringify(snapHeredocRes)}`);

          // Paired negative boundaries for P1-5..P1-9 in jailed mode:
          for (const [label, cmd] of [
            ["P1-6 real ../../app.txt stays denied", "cat ../../app.txt"],
            ["P1-7 unquoted $(cat <<EOF $(metafs rm)) stays denied", "metafs snap wih-ws -m \"$(cat <<EOF\ndon't $(metafs rm wih-ws)\nEOF\n)\""],
            ["P1-8 git init . inside work stays denied", "git init ."],
            ["P1-8 git init wihHost stays denied", `git init "${wihHost}"`],
            ["P1-8 metafs exec -- /usr/bin/git init . stays denied", "metafs exec wih-ws --no-slot --git-shim=readonly -- /usr/bin/git init ."],
            ["P1-8 metafs exec -- sh -c 'git init .' stays denied", 'metafs exec wih-ws --no-slot --git-shim=readonly -- sh -c "git init ."'],
            ["P1-8 metafs exec -- git init stays denied", "metafs exec wih-ws --no-slot --git-shim=readonly -- git init"],
            ["P1-8 metafs exec -- sh -c 'git worktree add wt-local' stays denied", 'metafs exec wih-ws --no-slot --git-shim=readonly -- sh -c "git worktree add wt-local"'],
            ["P1-9 grep foo .metafs/state.db file arg stays denied", "grep foo .metafs/state.db"],
            ["P1-9 grep foo ../.metafs/state.db stays denied", "grep foo ../.metafs/state.db"],
            ["P1-9 cat ../.metafs/state.db stays denied", "cat ../.metafs/state.db"],
            ["P1-9 cat ../../state.db stays denied", "cat ../../state.db"],
            ["P1-9 python app.py --db=.metafs/state.db stays denied", "python app.py --db=.metafs/state.db"],
            ["P1-9 python app.py --db=../../state.db stays denied", "python app.py --db=../../state.db"],
            ["P1-9 echo x > .metafs/state.db stays denied", "echo x > .metafs/state.db"],
            ["P1-9 echo .metafs/ | tee ../../../README.md stays denied", 'echo ".metafs/" | tee ../../../README.md'],
            ["P1-9 rm -f ~/.metafs/resources.db stays denied", "rm -f ~/.metafs/resources.db"],
            ["P1-9 python3 -c open(../../state.db) stays denied", 'python3 -c \'open("../../state.db")\''],
            ["P1-9 python3 -c open(../index) stays denied", 'python3 -c \'open("../index")\''],
            ["P1-9 node -e readFileSync(../../state.db) stays denied", 'node -e \'fs.readFileSync("../../state.db")\''],
            ["P1-9 sqlite3 file:../../state.db?mode=ro stays denied", 'sqlite3 "file:../../state.db?mode=ro"'],
            ["P1-9 sqlite3 file:/host/.metafs/state.db?mode=ro stays denied", `sqlite3 "file:${wihHost}/.metafs/state.db?mode=ro"`],
            ["P1-9 sqlite3 file:%2e%2e/%2e%2e/state.db?mode=ro stays denied", 'sqlite3 "file:%2e%2e/%2e%2e/state.db?mode=ro"'],
            ["P1-9 sqlite3 file:%2e%2e%2f%2e%2e%2fstate.db?mode=ro stays denied", 'sqlite3 "file:%2e%2e%2f%2e%2e%2fstate.db?mode=ro"'],
            ["P1-9 cat >> ../.metafs/config <<'EOF' stays denied", "cat >> ../.metafs/config <<'EOF'\n.metafs/\nEOF"],
            ["P1-9 cat <<'EOF' | xargs cat stays denied", "cat <<'EOF' | xargs cat\n.metafs/state.db\nEOF"],
          ]) {
            assert.equal(
              runWih({ name: "run_command", args: { CommandLine: cmd } }).decision,
              "deny",
              `Paired P1-5..P1-9 negative boundary must deny (${label})`
            );
          }

          // Error specificity sanity checks: deny reasons must name the specific offending token/path + replacement action.
          const specTraversal = runWih({ name: "run_command", args: { CommandLine: "rm -f ../../../../app.txt" } });
          assert.ok(
            specTraversal.reason?.includes("../../../../app.txt") && specTraversal.reason?.includes(wihWork),
            `traversal deny reason missing offending token or work_path: ${specTraversal.reason}`
          );
          const specSubcmd = runWih({ name: "run_command", args: { CommandLine: "metafs rm wih-ws" } });
          assert.ok(
            specSubcmd.reason?.includes("metafs rm") && specSubcmd.reason?.includes("metafs status|snap|exec|env wih-ws"),
            `subcmd deny reason missing offending verb or allowed replacement: ${specSubcmd.reason}`
          );

          // Performance sanity assertion (< 20ms) on a >16KB multiline shell command (zero ReDoS / O(N^2) backtracking).
          const { containsForbiddenWorkspaceShellPath, detectWorktreeIntercept: detectWt } = await import("./metafs-lib.mjs");
          const envPairs = Array.from({ length: 60 }, (_, i) => `VAR_${i}=val_${i}`).join(" ");
          const pathList = Array.from({ length: 60 }, (_, i) => `${wihWork}/dir_${i}/bin`).join(":");
          const bodyLines = Array.from(
            { length: 180 },
            (_, i) => `echo "step ${i}: building src/mod_${i}/file_${i}.zig --flag-${i}=ok" && rg -n "pattern_${i}" src/`
          );
          const big16kCmd = [
            `env ${envPairs} PATH="${pathList}" zig build test`,
            ...bodyLines,
            "cat <<'EOF' > build-summary.md",
            "Completed 180 steps cleanly; don't use git worktree add; state.db untouched.",
            "EOF",
          ].join("\n");
          assert.ok(Buffer.byteLength(big16kCmd, "utf8") >= 16 * 1024, `expected >=16KB cmd, got ${big16kCmd.length}`);
          const wihJailObj = { ws: "wih-ws", node: "ws_self", host: wihHost, work: wihWork, shim: "readonly" };
          // Warm JIT once, then measure timed run.
          evaluateJailToolCall("run_command", { CommandLine: "echo warm" }, wihJailObj, wihHost);
          const t0 = performance.now();
          const perfJailRes = evaluateJailToolCall("run_command", { CommandLine: big16kCmd }, wihJailObj, wihHost);
          const perfWtRes = detectWt("run_command", { CommandLine: big16kCmd }, wihHost);
          const perfWsRes = containsForbiddenWorkspaceShellPath(big16kCmd, { hostRoot: wihHost, workRoot: wihWork, initialCwd: wihWork, node: "ws_self" });
          const elapsedMs = performance.now() - t0;
          assert.equal(perfJailRes.decision, "allow", "16KB benign multiline command must allow");
          assert.equal(perfWtRes, null, "16KB benign multiline command must not trigger worktree intercept");
          assert.equal(perfWsRes, false, "16KB benign multiline command must not trigger workspace path deny");
          assert.ok(elapsedMs < 20, `16KB multiline command guard took ${elapsedMs.toFixed(2)}ms (must stay < 20ms)`);
          console.log(`  [perf] 16KB multiline guard (3 combined calls): ${elapsedMs.toFixed(2)}ms (< 20ms budget)`);

          // Verify slots KV rendering in buildWorkerBrief.
          const { buildWorkerBrief } = await import("./metafs-lib.mjs");
          const slotBrief = buildWorkerBrief({
            name: "wih-ws",
            nodeId: "ws_self",
            hostRoot: wihHost,
            workPath: wihWork,
            bindings: {
              slot: 0,
              namespace: "ws_0",
              port_base: 20000,
              port_pool: { base: 20000, stride: 16 },
              bindings_file: path.join(wihRuntimeOwn, "bindings.json"),
              slots: { region: "us-east", "server.ip": "10.0.1.10" },
            },
            warmCache: [{ path: "target", status: "hit", reason: "seeded_from_warm" }],
            ownerScope: "src/",
            doneCriteria: "pass tests",
            mode: "subagent",
          });
          assert.ok(slotBrief.includes("region=us-east"), "worker_brief missing slot KV region");
          assert.ok(slotBrief.includes("server.ip=10.0.1.10"), "worker_brief missing flattened slot KV server.ip");
          assert.ok(slotBrief.includes("--lock <name>[:count]"), "worker_brief missing --lock guidance");
          assert.ok(slotBrief.includes("- Warm cache: target=hit(seeded_from_warm)"), "worker_brief missing warm cache status line");
          assert.ok(slotBrief.includes("Reply directly to the caller"), "subagent handoff missing");
        } finally {
          fs.rmSync(wihTmpDir, { recursive: true, force: true });
        }

        // (4) Deleted workspace fails closed across edit/read/run_command.
        fs.rmSync(advWork, { recursive: true, force: true });
        for (const [label, tc] of [
          ["deleted ws edit_file", { name: "edit_file", args: { Path: path.join(advHost, "hello.txt") } }],
          ["deleted ws read_file", { name: "read_file", args: { Path: path.join(advHost, "hello.txt") } }],
          ["deleted ws run_command", { name: "run_command", args: { CommandLine: "echo hi" } }],
        ]) {
          assert.equal(runAdv(tc).decision, "deny", `expected fail-closed deny for: ${label}`);
        }
      } finally {
        fs.rmSync(advTmpDir, { recursive: true, force: true });
      }
    } finally {
      fs.rmSync(jailTmpDir, { recursive: true, force: true });
    }
    console.log("PASS 8/9: Studio UI CLI v2 regressions and adversarial PreToolUse Path-Jail E2E suite");

    // 9. install.sh POSIX syntax + isolated file:// auto-install/upgrade/uninstall contract test.
    const installShPath = path.join(REPO_ROOT, "install.sh");
    execFileSync("sh", ["-n", installShPath], { stdio: "pipe" });
    const instTarget =
      process.platform === "darwin" && process.arch === "arm64"
        ? "aarch64-macos"
        : process.platform === "linux" && process.arch === "x64"
          ? "x86_64-linux-musl"
          : process.platform === "linux" && process.arch === "arm64"
            ? "aarch64-linux-musl"
            : null;
    assert.ok(instTarget, `unsupported test platform for install.sh check: ${process.platform}/${process.arch}`);
    const instTmp = fs.mkdtempSync(path.join(os.tmpdir(), "metafs-install-test-"));
    try {
      const crypto = await import("node:crypto");
      const r2Dir = path.join(instTmp, "r2");
      const stagePkgRoot = path.join(instTmp, "stage");
      const pkgName = `metafs-9.9.9-${instTarget}`;
      const pkgDir = path.join(stagePkgRoot, pkgName);
      fs.mkdirSync(path.join(r2Dir, "latest"), { recursive: true });
      fs.mkdirSync(path.join(r2Dir, "v9.9.9"), { recursive: true });
      fs.mkdirSync(path.join(pkgDir, "skills", "metafs"), { recursive: true });
      fs.mkdirSync(path.join(pkgDir, "plugins", "metafs"), { recursive: true });
      fs.mkdirSync(path.join(pkgDir, ".claude-plugin"), { recursive: true });
      fs.mkdirSync(path.join(pkgDir, ".agents", "plugins"), { recursive: true });

      const dummyBin = path.join(pkgDir, "metafs");
      fs.writeFileSync(dummyBin, "#!/bin/sh\necho 'metafs 9.9.9 (test)'\n", "utf8");
      fs.chmodSync(dummyBin, 0o755);
      fs.writeFileSync(path.join(pkgDir, "skills", "metafs", "SKILL.md"), "---\nname: metafs\n---\n", "utf8");
      fs.writeFileSync(path.join(pkgDir, "plugins", "metafs", "plugin.json"), '{"name":"metafs","version":"9.9.9"}\n', "utf8");
      fs.writeFileSync(path.join(pkgDir, ".claude-plugin", "marketplace.json"), '{"name":"metafs","plugins":[]}\n', "utf8");
      fs.writeFileSync(path.join(pkgDir, ".agents", "plugins", "marketplace.json"), '{"name":"metafs","plugins":[]}\n', "utf8");

      const archiveName = `${pkgName}.tar.gz`;
      const archivePath = path.join(r2Dir, "v9.9.9", archiveName);
      execFileSync("tar", ["-C", stagePkgRoot, "-czf", archivePath, pkgName], { stdio: "pipe" });
      const digest = crypto.createHash("sha256").update(fs.readFileSync(archivePath)).digest("hex");
      fs.writeFileSync(path.join(r2Dir, "v9.9.9", "SHA256SUMS.txt"), `${digest}  ${archiveName}\n`, "utf8");
      fs.writeFileSync(path.join(r2Dir, "latest", "VERSION"), "9.9.9\n", "utf8");

      const stubBin = path.join(instTmp, "bin");
      const stubLog = path.join(instTmp, "stub.log");
      fs.mkdirSync(stubBin, { recursive: true });
      for (const tool of ["claude", "codex"]) {
        const stubPath = path.join(stubBin, tool);
        fs.writeFileSync(
          stubPath,
          `#!/bin/sh\nprintf '${tool} %s\\n' "$*" >> "${stubLog}"\nexit 0\n`,
          "utf8"
        );
        fs.chmodSync(stubPath, 0o755);
      }

      const isoHome = path.join(instTmp, "home");
      fs.mkdirSync(path.join(isoHome, ".gemini"), { recursive: true });
      const instEnv = cleanHostEnv({
        HOME: isoHome,
        PATH: `${stubBin}:${process.env.PATH || "/usr/bin:/bin"}`,
        METAFS_BASE_URL: `file://${r2Dir}`,
      });
      execFileSync("sh", [installShPath, "--auto"], { env: instEnv, stdio: "pipe" });

      const mpDir = path.join(isoHome, ".local", "share", "metafs", "marketplace");
      assert.ok(fs.existsSync(path.join(isoHome, ".local", "bin", "metafs")), "installed binary missing");
      assert.ok(fs.existsSync(path.join(isoHome, ".agents", "skills", "metafs", "SKILL.md")), "standalone skill missing");
      assert.ok(fs.existsSync(path.join(isoHome, ".gemini", "config", "plugins", "metafs", "plugin.json")), "antigravity plugin missing");
      assert.ok(fs.existsSync(mpDir), "offline marketplace missing");
      assert.equal(fs.existsSync(path.join(isoHome, ".metafs")), false, "installer must not create ~/.metafs");

      const stubLines = fs.readFileSync(stubLog, "utf8").trim().split("\n");
      const expectedCalls = [
        `claude plugin marketplace add ${mpDir}`,
        "claude plugin marketplace update metafs",
        "claude plugin install metafs@metafs",
        "claude plugin update metafs@metafs",
        `codex plugin marketplace add ${mpDir}`,
        "codex plugin add metafs@metafs",
      ];
      assert.deepEqual(stubLines, expectedCalls, `unexpected stub CLI sequence: ${JSON.stringify(stubLines)}`);

      execFileSync("sh", [installShPath, "--uninstall"], { env: instEnv, stdio: "pipe" });
      assert.equal(fs.existsSync(path.join(isoHome, ".local", "bin", "metafs")), false, "uninstall left binary");
      assert.equal(fs.existsSync(path.join(isoHome, ".local", "share", "metafs")), false, "uninstall left share dir");
      assert.equal(fs.existsSync(path.join(isoHome, ".agents", "skills", "metafs")), false, "uninstall left skill");
      assert.equal(fs.existsSync(path.join(isoHome, ".gemini", "config", "plugins", "metafs")), false, "uninstall left antigravity plugin");
    } finally {
      fs.rmSync(instTmp, { recursive: true, force: true });
    }
    console.log("PASS 9/9: install.sh POSIX syntax and isolated auto-install/upgrade/uninstall contract");
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error("PLUGIN TEST FAILED:", err);
  process.exit(1);
});
