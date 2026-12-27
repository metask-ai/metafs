import readline from "node:readline";
import {
  buildWorkerBrief,
  findGitRoot,
  resolveMetafsBin,
  runGitPorcelain,
  runMetafsJson,
} from "./metafs-lib.mjs";

const SERVER_INFO = {
  name: "metafs-core",
  version: "1.0.0",
};

const SUPPORTED_PROTOCOL_VERSIONS = new Set(["2025-03-26", "2024-11-05"]);

const TOOLS = [
  {
    name: "metafs_overview",
    description:
      "Read-only aggregated MetaFS status for a repository: runs `metafs ls`, `metafs refs`, `metafs leases`, `metafs ops`, and host `git status --porcelain` in one call. Use before spawning workers or before landing worker changes to confirm host cleanliness and zero blocking leases/ops.",
    inputSchema: {
      type: "object",
      properties: {
        cwd: {
          type: "string",
          description: "Absolute path inside the target repository (defaults to server cwd).",
        },
        include_deleted: {
          type: "boolean",
          description: "Include deleted workspace audit rows (`metafs ls --deleted`).",
        },
        toolSummary: {
          type: "string",
          description: "Optional short display summary.",
        },
      },
      additionalProperties: true,
    },
  },
  {
    name: "metafs_prepare_worker",
    description:
      "Provision an isolated MetaFS CoW workspace for a parallel agent or `/swarm` worker (replacing `git worktree` / `workspace: \"share\"`). Runs `metafs create <name> --from <from> --json` and returns `work_path`, `bindings`, `effects`, and a ready-to-paste `worker_brief` for `swarm(action: \"add\", workspace: \"inherit\")`.",
    inputSchema: {
      type: "object",
      properties: {
        name: {
          type: "string",
          description: "Workspace name (match the swarm worker roster name, e.g. `parser-fix`).",
        },
        owner_scope: {
          type: "string",
          description: "Exact files, modules, or scope this worker owns.",
        },
        done_criteria: {
          type: "string",
          description: "Exact verification commands and completion conditions for this worker.",
        },
        cwd: {
          type: "string",
          description: "Absolute path inside the target repository (defaults to server cwd).",
        },
        from: {
          type: "string",
          description: "Source tree or snapshot (default: `host`). Examples: `host`, `ws-a`, `ws-a@ckpt-2`.",
        },
        seeds: {
          type: "string",
          description: "Explicit `--seeds` value (`host`, `<ws>`, or `none`), required when `from` is a pin or raw SHA.",
        },
        git_shim: {
          type: "string",
          enum: ["readonly", "off"],
          description: "Git shim mode embedded in the generated worker `metafs exec` instructions (default: `readonly`).",
        },
        no_snap_source: {
          type: "boolean",
          description: "Pass `--no-snap-source` to reject dirty source workspaces.",
        },
        require_clean: {
          type: "boolean",
          description: "Pass `--require-clean` to fail if source changes during clone.",
        },
        dry_run: {
          type: "boolean",
          description: "Pass `--dry-run` to preview isomorphic `effects` without mutating state.",
        },
        toolSummary: {
          type: "string",
          description: "Optional short display summary.",
        },
      },
      required: ["name", "owner_scope", "done_criteria"],
      additionalProperties: true,
    },
  },
];

function send(msg) {
  process.stdout.write(`${JSON.stringify(msg)}\n`);
}

function sendResult(id, result) {
  send({ jsonrpc: "2.0", id, result });
}

function sendError(id, code, message, data) {
  const err = { code, message };
  if (data !== undefined) err.data = data;
  send({ jsonrpc: "2.0", id, error: err });
}

function toolJsonResult(payload, isError = false) {
  return {
    content: [{ type: "text", text: JSON.stringify(payload, null, 2) }],
    isError,
  };
}

function validateSafeArg(val, label) {
  if (typeof val !== "string" || val.trim().length === 0) {
    throw new Error(`\`${label}\` must be a non-empty string`);
  }
  const s = val.trim();
  if (s.startsWith("-")) {
    throw new Error(`\`${label}\` must not start with '-'`);
  }
  if (/[\r\n\0]/.test(s)) {
    throw new Error(`\`${label}\` must not contain control characters`);
  }
  return s;
}

async function handleOverview(args) {
  const cwd = typeof args.cwd === "string" && args.cwd.trim() ? args.cwd.trim() : process.cwd();
  const gitRoot = findGitRoot(cwd);
  const bin = resolveMetafsBin();

  if (!gitRoot) {
    return toolJsonResult({ ok: false, error: "NOT_A_GIT_REPO", message: `No .git ancestor found from ${cwd}` }, true);
  }
  if (!bin) {
    return toolJsonResult(
      {
        ok: false,
        error: "METAFS_BIN_NOT_FOUND",
        message: "MetaFS binary `metafs` not found on PATH, ~/.local/bin, or $PLUGIN_DATA/bin",
        hint: "Install metafs to ~/.local/bin/metafs (or set METAFS_BIN) and retry.",
      },
      true
    );
  }

  const lsArgs = args.include_deleted ? ["ls", "--deleted"] : ["ls"];
  const [lsRes, refsRes, leasesRes, opsRes, hostGit] = await Promise.all([
    runMetafsJson(lsArgs, gitRoot, 10000),
    runMetafsJson(["refs"], gitRoot, 10000),
    runMetafsJson(["leases"], gitRoot, 10000),
    runMetafsJson(["ops"], gitRoot, 10000),
    runGitPorcelain(gitRoot, 5000),
  ]);

  if (!lsRes.ok) {
    return toolJsonResult(
      {
        ok: false,
        initialized: false,
        git_root: gitRoot,
        metafs_bin: bin,
        host_git: hostGit,
        metafs_error: lsRes.json?.error || { message: lsRes.stderr || "metafs ls failed" },
      },
      true
    );
  }

  const workspaces = Array.isArray(lsRes.json?.data?.workspaces) ? lsRes.json.data.workspaces : [];
  const deleted = Array.isArray(lsRes.json?.data?.deleted) ? lsRes.json.data.deleted : undefined;
  const refs = refsRes.json?.data || null;
  const leases = leasesRes.json?.data || null;
  const ops = opsRes.json?.data || null;
  const blockingOps = Array.isArray(ops?.ops)
    ? ops.ops.filter((o) => o.status === "needs_doctor" || o.status === "in_progress" || o.status === "pending")
    : [];

  return toolJsonResult({
    ok: true,
    initialized: true,
    git_root: gitRoot,
    metafs_bin: bin,
    host_git: hostGit,
    summary: {
      workspace_count: workspaces.length,
      blocking_ops_count: blockingOps.length,
      host_dirty_count: hostGit.dirtyCount,
      pin_count: Array.isArray(refs?.pins) ? refs.pins.length : 0,
    },
    workspaces: workspaces.map((w) => ({
      name: w.name,
      node_id: w.node_id,
      state: w.state,
      work_path: w.work_path,
      slot: w.slot ?? w.bindings?.slot ?? null,
      next_seq: w.next_seq,
      unexported_changes: w.unexported_changes,
      ports: w.bindings?.ports || null,
    })),
    deleted,
    pins: refs?.pins || [],
    leases,
    blocking_ops: blockingOps,
  });
}

async function handlePrepareWorker(args) {
  let name;
  let ownerScope;
  let doneCriteria;
  try {
    name = validateSafeArg(args.name, "name");
    ownerScope = validateSafeArg(args.owner_scope, "owner_scope");
    doneCriteria = validateSafeArg(args.done_criteria, "done_criteria");
  } catch (err) {
    return toolJsonResult({ ok: false, error: "INVALID_ARGS", message: String(err.message || err) }, true);
  }

  const cwd = typeof args.cwd === "string" && args.cwd.trim() ? args.cwd.trim() : process.cwd();
  const gitRoot = findGitRoot(cwd);
  const bin = resolveMetafsBin();
  if (!gitRoot) {
    return toolJsonResult({ ok: false, error: "NOT_A_GIT_REPO", message: `No .git ancestor found from ${cwd}` }, true);
  }
  if (!bin) {
    return toolJsonResult(
      {
        ok: false,
        error: "METAFS_BIN_NOT_FOUND",
        message: "MetaFS binary `metafs` not found on PATH, ~/.local/bin, or $PLUGIN_DATA/bin",
      },
      true
    );
  }

  const from = typeof args.from === "string" && args.from.trim() ? validateSafeArg(args.from, "from") : "host";
  const gitShim = args.git_shim === "off" ? "off" : "readonly";

  const cliArgs = ["create", name, "--from", from];
  if (typeof args.seeds === "string" && args.seeds.trim()) {
    cliArgs.push("--seeds", validateSafeArg(args.seeds, "seeds"));
  }
  if (args.no_snap_source === true) cliArgs.push("--no-snap-source");
  if (args.require_clean === true) cliArgs.push("--require-clean");
  if (args.dry_run === true) cliArgs.push("--dry-run");

  const res = await runMetafsJson(cliArgs, gitRoot, 60000);
  if (!res.ok || !res.json?.ok) {
    return toolJsonResult(
      {
        ok: false,
        git_root: gitRoot,
        metafs_bin: bin,
        command: `metafs ${cliArgs.join(" ")} --json`,
        exit_code: res.exitCode,
        response: res.json,
        stderr: res.stderr || undefined,
      },
      true
    );
  }

  const data = res.json.data || {};
  const workPath = data.work_path || `<dry-run:${name}/work>`;
  const workerBrief = buildWorkerBrief({
    name,
    hostRoot: gitRoot,
    workPath,
    bindings: data.bindings || null,
    ownerScope,
    doneCriteria,
    gitShim,
    metafsBin: "metafs",
  });

  return toolJsonResult({
    ok: true,
    dry_run: Boolean(res.json.dry_run),
    op_id: res.json.op_id ?? null,
    node_id: data.node_id ?? null,
    name,
    work_path: workPath,
    bindings: data.bindings ?? null,
    effects: res.json.effects ?? null,
    warnings: res.json.warnings ?? [],
    recommended_swarm_call: {
      action: "add",
      name,
      workspace: "inherit",
    },
    worker_brief: workerBrief,
  });
}

async function handleRequest(msg) {
  const { id, method, params } = msg;
  if (method === "notifications/initialized" || method === "notifications/cancelled") {
    return;
  }
  if (id === undefined) return;

  try {
    if (method === "initialize") {
      const reqVer = params?.protocolVersion;
      const protocolVersion = SUPPORTED_PROTOCOL_VERSIONS.has(reqVer) ? reqVer : "2025-03-26";
      sendResult(id, {
        protocolVersion,
        capabilities: { tools: {} },
        serverInfo: SERVER_INFO,
      });
      return;
    }

    if (method === "ping") {
      sendResult(id, {});
      return;
    }

    if (method === "tools/list") {
      sendResult(id, { tools: TOOLS });
      return;
    }

    if (method === "tools/call") {
      const toolName = params?.name;
      const args = params?.arguments || {};
      if (toolName === "metafs_overview") {
        sendResult(id, await handleOverview(args));
        return;
      }
      if (toolName === "metafs_prepare_worker") {
        sendResult(id, await handlePrepareWorker(args));
        return;
      }
      sendError(id, -32602, `Unknown tool: ${toolName}`);
      return;
    }

    sendError(id, -32601, `Method not found: ${method}`);
  } catch (err) {
    sendError(id, -32603, String(err?.message || err));
  }
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let msg;
  try {
    msg = JSON.parse(trimmed);
  } catch (err) {
    sendError(null, -32700, `Parse error: ${String(err?.message || err)}`);
    return;
  }
  handleRequest(msg).catch((err) => {
    if (msg?.id !== undefined) {
      sendError(msg.id, -32603, String(err?.message || err));
    }
  });
});
