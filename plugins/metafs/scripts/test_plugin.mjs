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

function runHook(scriptRel, payload, extraEnv = {}) {
  const scriptPath = path.join(PLUGIN_DIR, "scripts", scriptRel);
  const stdout = execFileSync(process.execPath, [scriptPath], {
    cwd: PLUGIN_DIR,
    input: JSON.stringify(payload),
    encoding: "utf8",
    env: { ...process.env, ...extraEnv },
    timeout: 5000,
  });
  return JSON.parse(stdout.trim());
}

class McpClient {
  constructor(env) {
    this.child = spawn(process.execPath, [path.join(PLUGIN_DIR, "scripts", "mcp-server.mjs")], {
      cwd: PLUGIN_DIR,
      env: { ...process.env, ...env },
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

  JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "hooks.json"), "utf8"));
  JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "mcp_config.json"), "utf8"));
  console.log("PASS 1/5: plugin bundle schema, rules hygiene, and skill parity");

  // 2. Setup isolated temp git repo + temp METAFS_HOME.
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "metafs-plugin-test-"));
  const repoDir = path.join(tmpRoot, "repo");
  const metafsHome = path.join(tmpRoot, "metafs_home");
  fs.mkdirSync(repoDir, { recursive: true });
  fs.mkdirSync(metafsHome, { recursive: true });

  const gitEnv = {
    ...process.env,
    METAFS_HOME: metafsHome,
    GIT_AUTHOR_NAME: "Test",
    GIT_AUTHOR_EMAIL: "test@localhost",
    GIT_COMMITTER_NAME: "Test",
    GIT_COMMITTER_EMAIL: "test@localhost",
  };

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
    console.log("PASS 2/5: hooks stay silent/allow on non-MetaFS repos");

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
    console.log(`PASS 3/5: SessionStart (2 modes) and PreToolUse (${preCases.length}/${preCases.length} cases)`);

    // 5. Test MCP server over real stdio JSON-RPC pipe.
    const client = new McpClient(testEnv);
    try {
      const init = await client.request("initialize", {
        protocolVersion: "2025-03-26",
        capabilities: {},
        clientInfo: { name: "test", version: "1.0.0" },
      });
      assert.equal(init.result.protocolVersion, "2025-03-26");
      assert.equal(init.result.serverInfo.name, "metafs-core");
      client.notify("notifications/initialized", {});

      const ping = await client.request("ping", {});
      assert.deepEqual(ping.result, {});

      const listed = await client.request("tools/list", {});
      const toolNames = listed.result.tools.map((t) => t.name).sort();
      assert.deepEqual(toolNames, ["metafs_overview", "metafs_prepare_worker"]);

      const ov1 = await client.request("tools/call", {
        name: "metafs_overview",
        arguments: { cwd: repoDir, toolSummary: "Check overview" },
      });
      assert.equal(ov1.result.isError, false);
      const ov1Data = JSON.parse(ov1.result.content[0].text);
      assert.equal(ov1Data.ok, true);
      assert.equal(ov1Data.summary.workspace_count, 0);
      assert.equal(ov1Data.summary.host_dirty_count, 0);

      const prepDry = await client.request("tools/call", {
        name: "metafs_prepare_worker",
        arguments: {
          cwd: repoDir,
          name: "w-parser",
          owner_scope: "src/parser.zig",
          done_criteria: "zig build test passes",
          dry_run: true,
          toolSummary: "Dry-run prepare worker",
        },
      });
      assert.equal(prepDry.result.isError, false);
      const dryData = JSON.parse(prepDry.result.content[0].text);
      assert.equal(dryData.ok, true);
      assert.equal(dryData.dry_run, true);
      assert.equal(dryData.recommended_swarm_call.workspace, "inherit");

      const prepReal = await client.request("tools/call", {
        name: "metafs_prepare_worker",
        arguments: {
          cwd: repoDir,
          name: "w-parser",
          owner_scope: "src/parser.zig",
          done_criteria: "zig build test passes",
          git_shim: "readonly",
          toolSummary: "Prepare worker workspace",
        },
      });
      assert.equal(prepReal.result.isError, false);
      const realData = JSON.parse(prepReal.result.content[0].text);
      assert.equal(realData.ok, true);
      assert.equal(realData.dry_run, false);
      assert.ok(fs.existsSync(realData.work_path), "created work_path does not exist");
      assert.ok(realData.worker_brief.includes(realData.work_path), "worker_brief missing work_path");
      assert.ok(realData.worker_brief.includes("--git-shim=readonly"), "worker_brief missing --git-shim=readonly");
      assert.ok(realData.worker_brief.includes("src/parser.zig"), "worker_brief missing owner_scope");
      console.log("PASS 4/5: MCP stdio JSON-RPC (initialize, ping, tools/list, overview, prepare_worker dry-run & real)");

      const ov2 = await client.request("tools/call", {
        name: "metafs_overview",
        arguments: { cwd: repoDir },
      });
      const ov2Data = JSON.parse(ov2.result.content[0].text);
      assert.equal(ov2Data.summary.workspace_count, 1);
      assert.equal(ov2Data.workspaces[0].name, "w-parser");

      // Cleanup workspace cleanly via metafs rm.
      execFileSync(metafsBin, ["rm", "w-parser", "--discard-unexported", "--json"], { cwd: repoDir, env: gitEnv });
      const refsOut = execFileSync("git", ["for-each-ref", "refs/metafs"], { cwd: repoDir, env: gitEnv, encoding: "utf8" });
      assert.equal(refsOut.trim(), "", "Expected 0 refs/metafs after rm");
      console.log("PASS 5/5: overview reflects live workspace and O(1) rm leaves 0 refs");
    } finally {
      client.close();
    }
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error("PLUGIN TEST FAILED:", err);
  process.exit(1);
});
