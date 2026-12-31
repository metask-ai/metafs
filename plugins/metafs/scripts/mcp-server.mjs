import fs from "node:fs";
import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import {
  buildWorkerBrief,
  extractDeletedWorkspaces,
  extractRefsAndPins,
  findGitRoot,
  resolveMetafsBin,
  runGitPorcelain,
  runMetafsJson,
} from "./metafs-lib.mjs";

const SERVER_INFO = {
  name: "metafs-core",
  version: "2.0.2",
};

const SUPPORTED_PROTOCOL_VERSIONS = new Set(["2025-03-26", "2024-11-05"]);

const STUDIO_RESOURCE_URI = "ui://metafs/studio.html";
const STUDIO_RESOURCE_MIME = "text/html;profile=mcp-app";
const STUDIO_RESOURCE_META = { ui: { prefersBorder: false } };
const MAX_STUDIO_HTML_BYTES = 10 * 1024 * 1024;
const MAX_DIFF_PATCH_BYTES = 256 * 1024;
const DEFAULT_STUDIO_HTML_PATH = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "dist", "studio.html");
const ALLOWED_STUDIO_ACTIONS = new Set(["snap", "restore", "export", "rm", "pin", "unpin", "doctor", "gc"]);
const ALLOWED_EXPORT_ONTO = new Set(["head", "base"]);
const SHOW_CONCURRENCY = 6;

const STUDIO_RESOURCE = {
  uri: STUDIO_RESOURCE_URI,
  name: "MetaFS Studio",
  description: "Interactive MetaFS workspace, snapshot, pin, lease, op journal, diff, and dry-run action console.",
  mimeType: STUDIO_RESOURCE_MIME,
  _meta: STUDIO_RESOURCE_META,
};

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
      "Provision an isolated MetaFS CoW workspace for a parallel agent or `/swarm` worker (replacing `git worktree` / `workspace: \"share\"`). Runs `metafs create <name> --from <from> --json` and returns `work_path`, `bindings`, `warm_cache`, `effects`, `recommended_subagent_call`, `recommended_swarm_call`, and a guardrail-marked `worker_brief`.",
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
        mode: {
          type: "string",
          enum: ["subagent", "swarm"],
          description: "Orchestration handoff mode for `worker_brief` (default: `subagent`).",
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
  {
    name: "metafs_studio",
    description:
      "Open the interactive MetaFS Studio UI to inspect live workspaces, runtime bindings, pins/refs, build-slot leases, op journal, deleted audit history, live diffs, and dry-run-confirmed actions.",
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
    _meta: {
      ui: { resourceUri: STUDIO_RESOURCE_URI },
      "com.google.antigravity/ui": {
        entrypoints: [
          { type: "aux_pane", title: "MetaFS Studio" },
          { type: "global", title: "MetaFS Studio" },
        ],
      },
    },
  },
  {
    name: "app_studio_state",
    description: "App-only: fetch full structured MetaFS Studio state for a repository.",
    inputSchema: {
      type: "object",
      properties: {
        cwd: { type: "string" },
        include_deleted: { type: "boolean" },
      },
      additionalProperties: true,
    },
    _meta: { ui: { visibility: ["app"] } },
  },
  {
    name: "app_studio_diff",
    description: "App-only: compute a bounded MetaFS diff between two selectors (`from..to`).",
    inputSchema: {
      type: "object",
      properties: {
        cwd: { type: "string" },
        from: { type: "string" },
        to: { type: "string" },
        stat_only: { type: "boolean" },
      },
      required: ["from", "to"],
      additionalProperties: true,
    },
    _meta: { ui: { visibility: ["app"] } },
  },
  {
    name: "app_studio_action",
    description: "App-only: run an allowlisted MetaFS CLI action (with `--dry-run` preview support).",
    inputSchema: {
      type: "object",
      properties: {
        cwd: { type: "string" },
        action: {
          type: "string",
          enum: ["snap", "restore", "export", "rm", "pin", "unpin", "doctor", "gc"],
        },
        dry_run: { type: "boolean" },
        ws: { type: "string" },
        target: { type: "string" },
        message: { type: "string" },
        branch: { type: "string" },
        onto: { type: "string", enum: ["head", "base"] },
        pin_name: { type: "string" },
        discard_changes: { type: "boolean" },
        snap_first: { type: "boolean" },
        discard_unexported: { type: "boolean" },
        overwrite_ref: { type: "boolean" },
        repair: { type: "boolean" },
        rebuild_cache: { type: "boolean" },
        purge_warm_cache: { type: "boolean" },
      },
      required: ["action"],
      additionalProperties: true,
    },
    _meta: { ui: { visibility: ["app"] } },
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

function studioResult(structuredContent, text, isError = false) {
  return {
    content: [{ type: "text", text }],
    structuredContent,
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
  if (/[\x00-\x1f\x7f]/.test(s)) {
    throw new Error(`\`${label}\` must not contain control characters`);
  }
  return s;
}

function validateBriefText(val, label) {
  if (typeof val !== "string" || val.trim().length === 0) {
    throw new Error(`\`${label}\` must be a non-empty string`);
  }
  const s = val.trim();
  if (/[\x00-\x08\x0b-\x1f\x7f]/.test(s)) {
    throw new Error(`\`${label}\` must not contain control characters other than newline and tab`);
  }
  return s;
}

function validateDiffSelector(val, label) {
  const s = validateSafeArg(val, label);
  if (s.includes("..")) {
    throw new Error(`\`${label}\` must not contain '..'`);
  }
  return s;
}

function truncateUtf8(str, maxBytes) {
  const buf = Buffer.from(str, "utf8");
  if (buf.length <= maxBytes) {
    return { text: str, truncated: false };
  }
  let end = maxBytes;
  while (end > 0 && (buf[end] & 0xc0) === 0x80) end -= 1;
  return { text: buf.subarray(0, end).toString("utf8"), truncated: true };
}

function formatDisplayCommand(cliArgs) {
  const parts = ["metafs", ...cliArgs, "--json"].map((arg) => (/[\s"'\\]/.test(arg) ? JSON.stringify(arg) : arg));
  return parts.join(" ");
}

function resolveRepoContext(args) {
  const cwd = typeof args.cwd === "string" && args.cwd.trim() ? args.cwd.trim() : process.cwd();
  const gitRoot = findGitRoot(cwd);
  const bin = resolveMetafsBin();
  return { cwd, gitRoot, bin };
}

async function mapWithConcurrency(items, limit, fn) {
  const results = new Array(items.length);
  let nextIdx = 0;
  const workerCount = Math.min(limit, items.length);
  const workers = Array.from({ length: workerCount }, async () => {
    while (true) {
      const idx = nextIdx;
      nextIdx += 1;
      if (idx >= items.length) return;
      results[idx] = await fn(items[idx], idx);
    }
  });
  await Promise.all(workers);
  return results;
}

function readStudioHtmlResource() {
  const envPath = typeof process.env.METAFS_STUDIO_HTML === "string" ? process.env.METAFS_STUDIO_HTML.trim() : "";
  const htmlPath = path.resolve(envPath || DEFAULT_STUDIO_HTML_PATH);
  let stat;
  try {
    stat = fs.statSync(htmlPath);
  } catch (err) {
    const errObj = new Error(
      `Studio HTML resource not found at ${htmlPath} (${err?.code || err?.message || err}). Build plugins/metafs/studio-ui or set METAFS_STUDIO_HTML.`
    );
    errObj.code = -32602;
    throw errObj;
  }
  if (!stat.isFile()) {
    const errObj = new Error(`Studio HTML resource path is not a regular file: ${htmlPath}`);
    errObj.code = -32602;
    throw errObj;
  }
  if (stat.size > MAX_STUDIO_HTML_BYTES) {
    const errObj = new Error(
      `Studio HTML resource exceeds 10 MiB limit (${stat.size} bytes): ${htmlPath}`
    );
    errObj.code = -32602;
    throw errObj;
  }
  const html = fs.readFileSync(htmlPath, "utf8");
  const byteLen = Buffer.byteLength(html, "utf8");
  if (byteLen > MAX_STUDIO_HTML_BYTES) {
    const errObj = new Error(
      `Studio HTML resource exceeds 10 MiB limit (${byteLen} bytes): ${htmlPath}`
    );
    errObj.code = -32602;
    throw errObj;
  }
  return html;
}

function isBlockingOp(op) {
  return op && (op.status === "needs_doctor" || op.status === "in_progress" || op.status === "pending");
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
  const deleted = args.include_deleted ? extractDeletedWorkspaces(lsRes.json?.data) : undefined;
  const { pins } = extractRefsAndPins(refsRes.json?.data);
  const leases = leasesRes.json?.data || null;
  const resourceLocks = Array.isArray(leases?.resource_locks) ? leases.resource_locks : [];
  const activeLocksCount = resourceLocks.filter(
    (l) => l && (l.alive_status === "alive" || l.alive_status === "indeterminate")
  ).length;
  const opsList = Array.isArray(opsRes.json?.data?.ops) ? opsRes.json.data.ops : [];
  const blockingOps = opsList.filter(isBlockingOp);

  return toolJsonResult({
    ok: true,
    initialized: true,
    git_root: gitRoot,
    metafs_bin: bin,
    host_git: hostGit,
    summary: {
      workspace_count: workspaces.length,
      blocking_ops_count: blockingOps.length,
      active_locks_count: activeLocksCount,
      host_dirty_count: hostGit.dirtyCount,
      pin_count: pins.length,
    },
    workspaces: workspaces.map((w) => ({
      name: w.name,
      node_id: w.node_id,
      state: w.state,
      work_path: w.work_path,
      slot: w.slot ?? w.bindings?.slot ?? null,
      next_seq: w.next_seq,
      unexported_changes: typeof w.export_fresh === "boolean" ? !w.export_fresh : Boolean(w.unexported_changes),
      ports: w.bindings?.ports || null,
      slots: w.slots || null,
    })),
    deleted,
    pins,
    leases,
    blocking_ops: blockingOps,
  });
}

async function buildStudioState(args) {
  const { cwd, gitRoot, bin } = resolveRepoContext(args);
  if (!gitRoot) {
    return {
      ok: false,
      initialized: false,
      error: "NOT_A_GIT_REPO",
      message: `No .git ancestor found from ${cwd}`,
    };
  }
  if (!bin) {
    return {
      ok: false,
      error: "METAFS_BIN_NOT_FOUND",
      message: "MetaFS binary `metafs` not found on PATH, ~/.local/bin, or $PLUGIN_DATA/bin",
    };
  }

  const includeDeleted = args.include_deleted === true;
  const lsArgs = includeDeleted ? ["ls", "--deleted"] : ["ls"];
  const [lsRes, refsRes, leasesRes, opsRes, hostGit] = await Promise.all([
    runMetafsJson(lsArgs, gitRoot, 10000),
    runMetafsJson(["refs"], gitRoot, 10000),
    runMetafsJson(["leases"], gitRoot, 10000),
    runMetafsJson(["ops", "--all"], gitRoot, 10000),
    runGitPorcelain(gitRoot, 5000),
  ]);

  if (!lsRes.ok) {
    return {
      ok: false,
      initialized: false,
      git_root: gitRoot,
      metafs_bin: bin,
      host_git: hostGit,
      error: lsRes.json?.error?.code || "METAFS_LS_FAILED",
      message: lsRes.json?.error?.message || lsRes.stderr || "metafs ls failed",
    };
  }

  const rawWorkspaces = Array.isArray(lsRes.json?.data?.workspaces) ? lsRes.json.data.workspaces : [];
  const deleted = includeDeleted ? extractDeletedWorkspaces(lsRes.json?.data) : [];
  const { refs, pins } = extractRefsAndPins(refsRes.json?.data);
  const leases = leasesRes.json?.data ?? { global_max_jobs: 0, used_pooled_jobs: 0, leases: [], resource_locks: [] };
  const ops = Array.isArray(opsRes.json?.data?.ops) ? opsRes.json.data.ops : [];
  const blockingOps = ops.filter(isBlockingOp);

  const workspaces = await mapWithConcurrency(rawWorkspaces, SHOW_CONCURRENCY, async (w) => {
    let bindings = w.bindings ?? null;
    if (!bindings && typeof w.name === "string" && w.name.length > 0 && !w.name.startsWith("-") && !/[\x00-\x1f\x7f]/.test(w.name)) {
      const showRes = await runMetafsJson(["show", w.name], gitRoot, 10000);
      if (showRes.ok && showRes.json?.data?.bindings && typeof showRes.json.data.bindings === "object") {
        bindings = showRes.json.data.bindings;
      }
    }
    const pool = bindings?.port_pool && typeof bindings.port_pool === "object" ? bindings.port_pool : null;
    return {
      name: w.name,
      node_id: w.node_id,
      state: w.state,
      work_path: w.work_path,
      slot: w.slot ?? bindings?.slot ?? null,
      namespace: bindings?.namespace ?? null,
      port_base: bindings?.port_base ?? pool?.base ?? null,
      port_stride: pool?.stride ?? null,
      next_seq: w.next_seq,
      unexported_changes: typeof w.export_fresh === "boolean" ? !w.export_fresh : Boolean(w.unexported_changes),
      base_commit_sha: w.base_commit_sha ?? null,
      cursor_commit_sha: w.cursor_commit_sha ?? null,
      ports: bindings?.ports && typeof bindings.ports === "object" ? bindings.ports : {},
      dirs: bindings?.dirs && typeof bindings.dirs === "object" ? bindings.dirs : {},
    };
  });

  return {
    ok: true,
    initialized: true,
    git_root: gitRoot,
    metafs_bin: bin,
    host_git: hostGit,
    summary: {
      workspace_count: workspaces.length,
      blocking_ops_count: blockingOps.length,
      host_dirty_count: hostGit.dirtyCount,
      pin_count: pins.length,
    },
    workspaces,
    deleted,
    pins,
    refs,
    leases,
    ops,
    blocking_ops: blockingOps,
  };
}

function summarizeStudioState(state) {
  if (!state.ok) {
    return `MetaFS Studio error (${state.error || "ERROR"}): ${state.message || "failed to load state"}`;
  }
  const repoName = path.basename(state.git_root || "") || state.git_root || "repo";
  const dirtyLabel =
    typeof state.host_git?.dirtyCount === "number"
      ? state.host_git.dirtyCount === 0
        ? "host clean"
        : `${state.host_git.dirtyCount} host dirty`
      : "host status unknown";
  return `MetaFS Studio (${repoName}): ${state.summary.workspace_count} workspace(s), ${state.summary.pin_count} pin(s), ${state.summary.blocking_ops_count} blocking op(s), ${dirtyLabel}.`;
}

async function handleStudio(args) {
  const state = await buildStudioState(args);
  return studioResult(state, summarizeStudioState(state), !state.ok);
}

async function handleAppStudioState(args) {
  const state = await buildStudioState(args);
  return studioResult(state, JSON.stringify(state), !state.ok);
}

async function handleAppStudioDiff(args) {
  let from;
  let to;
  try {
    from = validateDiffSelector(args.from, "from");
    to = validateDiffSelector(args.to, "to");
  } catch (err) {
    const payload = {
      ok: false,
      from: typeof args.from === "string" ? args.from : "",
      to: typeof args.to === "string" ? args.to : "",
      quadrant: null,
      files_changed: 0,
      additions: 0,
      deletions: 0,
      patch: "",
      truncated: false,
      error: String(err?.message || err),
    };
    return studioResult(payload, JSON.stringify(payload), true);
  }

  const { cwd, gitRoot, bin } = resolveRepoContext(args);
  if (!gitRoot || !bin) {
    const payload = {
      ok: false,
      from,
      to,
      quadrant: null,
      files_changed: 0,
      additions: 0,
      deletions: 0,
      patch: "",
      truncated: false,
      error: !gitRoot
        ? `No .git ancestor found from ${cwd}`
        : "MetaFS binary `metafs` not found on PATH, ~/.local/bin, or $PLUGIN_DATA/bin",
    };
    return studioResult(payload, JSON.stringify(payload), true);
  }

  const cliArgs = ["diff", `${from}..${to}`];
  if (args.stat_only === true) cliArgs.push("--stat");

  const res = await runMetafsJson(cliArgs, gitRoot, 30000);
  if (!res.ok || !res.json?.ok) {
    const payload = {
      ok: false,
      from,
      to,
      quadrant: null,
      files_changed: 0,
      additions: 0,
      deletions: 0,
      patch: "",
      truncated: false,
      error: res.json?.error?.message || res.stderr || "metafs diff failed",
    };
    return studioResult(payload, JSON.stringify(payload), true);
  }

  const data = res.json.data || {};
  const rawPatch = typeof data.patch === "string" ? data.patch : "";
  const { text: patch, truncated } = truncateUtf8(rawPatch, MAX_DIFF_PATCH_BYTES);
  const payload = {
    ok: true,
    from: data.from?.raw ?? from,
    to: data.to?.raw ?? to,
    quadrant: data.quadrant ?? null,
    files_changed: Number(data.files_changed ?? 0),
    additions: Number(data.additions ?? 0),
    deletions: Number(data.deletions ?? 0),
    patch,
    truncated,
  };
  return studioResult(payload, JSON.stringify(payload), false);
}

function buildStudioActionArgs(args) {
  const action = typeof args.action === "string" ? args.action.trim() : "";
  if (!ALLOWED_STUDIO_ACTIONS.has(action)) {
    throw new Error(`Invalid action \`${action}\`; allowed: ${[...ALLOWED_STUDIO_ACTIONS].join(", ")}`);
  }

  const cliArgs = [];
  switch (action) {
    case "snap": {
      const ws = validateSafeArg(args.ws, "ws");
      const message = validateBriefText(args.message, "message");
      if (message.startsWith("-")) throw new Error("`message` must not start with '-'");
      cliArgs.push("snap", ws, "-m", message);
      break;
    }
    case "restore": {
      const ws = validateSafeArg(args.ws, "ws");
      const target = validateSafeArg(args.target, "target");
      if (args.discard_changes === true && args.snap_first === true) {
        throw new Error("`discard_changes` and `snap_first` are mutually exclusive");
      }
      cliArgs.push("restore", ws, target);
      if (args.discard_changes === true) cliArgs.push("--discard-changes");
      if (args.snap_first === true) cliArgs.push("--snap-first");
      break;
    }
    case "export": {
      const exportTarget =
        typeof args.ws === "string" && args.ws.trim()
          ? validateSafeArg(args.ws, "ws")
          : validateSafeArg(args.target, "ws");
      const branch = validateSafeArg(args.branch, "branch");
      const message = validateBriefText(args.message, "message");
      if (message.startsWith("-")) throw new Error("`message` must not start with '-'");
      cliArgs.push("export", exportTarget, "--branch", branch, "-m", message);
      if (args.onto !== undefined && args.onto !== null && args.onto !== "") {
        if (typeof args.onto !== "string" || !ALLOWED_EXPORT_ONTO.has(args.onto)) {
          throw new Error("`onto` must be 'head' or 'base'");
        }
        cliArgs.push("--onto", args.onto);
      }
      if (args.overwrite_ref === true) cliArgs.push("--overwrite-ref");
      break;
    }
    case "rm": {
      const ws = validateSafeArg(args.ws, "ws");
      cliArgs.push("rm", ws);
      if (args.discard_unexported === true) cliArgs.push("--discard-unexported");
      break;
    }
    case "pin": {
      const target = validateSafeArg(args.target, "target");
      const pinName = validateSafeArg(args.pin_name, "pin_name");
      cliArgs.push("pin", target, pinName);
      if (args.overwrite_ref === true) cliArgs.push("--overwrite-ref");
      break;
    }
    case "unpin": {
      const pinName = validateSafeArg(args.pin_name, "pin_name");
      cliArgs.push("unpin", pinName);
      break;
    }
    case "doctor": {
      cliArgs.push("sys", "doctor");
      if (args.repair === true) cliArgs.push("--repair");
      if (args.rebuild_cache === true) cliArgs.push("--rebuild-cache");
      break;
    }
    case "gc": {
      cliArgs.push("sys", "gc");
      if (args.purge_warm_cache === true) cliArgs.push("--purge-warm-cache");
      break;
    }
  }
  if (args.dry_run === true) {
    cliArgs.push("--dry-run");
  }
  return cliArgs;
}

async function handleAppStudioAction(args) {
  const dryRun = args.dry_run === true;
  let cliArgs;
  try {
    cliArgs = buildStudioActionArgs(args);
  } catch (err) {
    const payload = {
      ok: false,
      command: null,
      dry_run: dryRun,
      op_id: null,
      data: null,
      effects: null,
      error: { code: "INVALID_ARGS", message: String(err?.message || err), retryable: false, hint: "" },
      warnings: [],
    };
    return studioResult(payload, JSON.stringify(payload), true);
  }

  const command = formatDisplayCommand(cliArgs);
  const { cwd, gitRoot, bin } = resolveRepoContext(args);
  if (!gitRoot || !bin) {
    const payload = {
      ok: false,
      command,
      dry_run: dryRun,
      op_id: null,
      data: null,
      effects: null,
      error: {
        code: !gitRoot ? "NOT_A_GIT_REPO" : "METAFS_BIN_NOT_FOUND",
        message: !gitRoot
          ? `No .git ancestor found from ${cwd}`
          : "MetaFS binary `metafs` not found on PATH, ~/.local/bin, or $PLUGIN_DATA/bin",
        retryable: false,
        hint: "",
      },
      warnings: [],
    };
    return studioResult(payload, JSON.stringify(payload), true);
  }

  const res = await runMetafsJson(cliArgs, gitRoot, 60000);
  const json = res.json;
  const ok = Boolean(res.ok && json?.ok);
  const payload = {
    ok,
    command,
    dry_run: Boolean(json?.dry_run ?? dryRun),
    op_id: json?.op_id ?? null,
    data: json?.data ?? null,
    effects: json?.effects ?? null,
    error: ok
      ? null
      : json?.error || { code: "COMMAND_FAILED", message: res.stderr || "MetaFS action failed", retryable: false, hint: "" },
    warnings: Array.isArray(json?.warnings) ? json.warnings : [],
  };
  return studioResult(payload, JSON.stringify(payload), !ok);
}

async function handlePrepareWorker(args) {
  let name;
  let ownerScope;
  let doneCriteria;
  let from;
  let seeds = null;
  try {
    name = validateSafeArg(args.name, "name");
    ownerScope = validateBriefText(args.owner_scope, "owner_scope");
    doneCriteria = validateBriefText(args.done_criteria, "done_criteria");
    from = typeof args.from === "string" && args.from.trim() ? validateSafeArg(args.from, "from") : "host";
    if (typeof args.seeds === "string" && args.seeds.trim()) {
      seeds = validateSafeArg(args.seeds, "seeds");
    }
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

  const gitShim = args.git_shim === "off" ? "off" : "readonly";
  const mode = args.mode === "swarm" ? "swarm" : "subagent";

  const cliArgs = ["create", name, "--from", from];
  if (seeds !== null) {
    cliArgs.push("--seeds", seeds);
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
    nodeId: data.node_id || "",
    hostRoot: gitRoot,
    workPath,
    bindings: data.bindings || null,
    warmCache: data.warm_cache ?? null,
    ownerScope,
    doneCriteria,
    gitShim,
    mode,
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
    warm_cache: data.warm_cache ?? null,
    effects: res.json.effects ?? null,
    warnings: res.json.warnings ?? [],
    recommended_subagent_call: {
      TypeName: "self",
      Workspace: "inherit",
    },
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
        capabilities: { tools: {}, resources: {} },
        serverInfo: SERVER_INFO,
      });
      return;
    }

    if (method === "ping") {
      sendResult(id, {});
      return;
    }

    if (method === "resources/list") {
      sendResult(id, { resources: [STUDIO_RESOURCE] });
      return;
    }

    if (method === "resources/read") {
      const uri = params?.uri;
      if (uri !== STUDIO_RESOURCE_URI) {
        sendError(id, -32602, `Unknown resource URI: ${uri}`);
        return;
      }
      let html;
      try {
        html = readStudioHtmlResource();
      } catch (err) {
        sendError(id, err?.code || -32602, String(err?.message || err));
        return;
      }
      sendResult(id, {
        contents: [
          {
            uri: STUDIO_RESOURCE_URI,
            mimeType: STUDIO_RESOURCE_MIME,
            text: html,
            _meta: STUDIO_RESOURCE_META,
          },
        ],
      });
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
      if (toolName === "metafs_studio") {
        sendResult(id, await handleStudio(args));
        return;
      }
      if (toolName === "app_studio_state") {
        sendResult(id, await handleAppStudioState(args));
        return;
      }
      if (toolName === "app_studio_diff") {
        sendResult(id, await handleAppStudioDiff(args));
        return;
      }
      if (toolName === "app_studio_action") {
        sendResult(id, await handleAppStudioAction(args));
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
