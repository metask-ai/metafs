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

  JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "hooks.json"), "utf8"));
  JSON.parse(fs.readFileSync(path.join(PLUGIN_DIR, "mcp_config.json"), "utf8"));
  console.log("PASS 1/7: plugin bundle schema, rules hygiene, and skill parity");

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
    console.log("PASS 2/7: hooks stay silent/allow on non-MetaFS repos");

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
    console.log(`PASS 3/7: SessionStart (2 modes) and PreToolUse (${preCases.length}/${preCases.length} cases)`);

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
        `PASS 4/7: MCP capabilities, tools/list (3 model + 3 app-only), resources/list & resources/read (${htmlBytes} bytes)`
      );

      const ov1 = await client.request("tools/call", {
        name: "metafs_overview",
        arguments: { cwd: repoDir, toolSummary: "Check overview" },
      });
      assert.equal(ov1.result.isError, false);
      const ov1Data = JSON.parse(ov1.result.content[0].text);
      assert.equal(ov1Data.ok, true);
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
      assert.equal(dryData.recommended_swarm_call.workspace, "inherit");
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
      assert.ok(fs.existsSync(realData.work_path), "created work_path does not exist");
      assert.ok(realData.worker_brief.includes(realData.work_path), "worker_brief missing work_path");
      assert.ok(realData.worker_brief.includes("--git-shim=readonly"), "worker_brief missing --git-shim=readonly");
      assert.ok(realData.worker_brief.includes(multilineScope), "worker_brief missing multiline owner_scope");
      assert.ok(realData.worker_brief.includes(multilineDone), "worker_brief missing multiline done_criteria");

      const ov2 = await client.request("tools/call", {
        name: "metafs_overview",
        arguments: { cwd: repoDir },
      });
      const ov2Data = JSON.parse(ov2.result.content[0].text);
      assert.equal(ov2Data.summary.workspace_count, 1);
      assert.equal(ov2Data.workspaces[0].name, "w-parser");
      console.log("PASS 5/7: Phase 1 overview and prepare_worker (dry-run, real, multiline scope/criteria)");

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
      console.log("PASS 6/7: metafs_studio, app_studio_state (include_deleted), and app_studio_diff");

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
      console.log("PASS 7/7: app_studio_action (snap/pin/unpin/doctor/rm dry_run+real), deleted audit, and 0 leaked refs");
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
