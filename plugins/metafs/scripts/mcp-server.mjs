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
  version: "2.1.3",
};
const SUPPORTED_PROTOCOL_VERSIONS = new Set(["2025-03-26", "2024-11-05"]);

const STUDIO_RESOURCE_URI = "ui://metafs/studio.html";
const STUDIO_RESOURCE_MIME = "text/html;profile=mcp-app";
const STUDIO_RESOURCE_META = { ui: { prefersBorder: false } };
const MAX_STUDIO_HTML_BYTES = 10 * 1024 * 1024;
const MAX_DIFF_PATCH_BYTES = 256 * 1024;
const DEFAULT_STUDIO_HTML_PATH = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "dist", "studio.html");
const STUDIO_ACTION_LIST = ["snap", "restore", "export", "rm", "pin", "unpin", "doctor", "gc"];
const ALLOWED_STUDIO_ACTIONS = new Set(STUDIO_ACTION_LIST);
const ALLOWED_EXPORT_ONTO = new Set(["head", "base"]);
const SHOW_CONCURRENCY = 6;
const BIN_MISSING_MSG = "MetaFS binary `metafs` not found on PATH, ~/.local/bin, or $PLUGIN_DATA/bin";
const BIN_MISSING_HINT = "Install metafs to ~/.local/bin/metafs (or set METAFS_BIN) and retry.";

const STUDIO_RESOURCE = {
  uri: STUDIO_RESOURCE_URI,
  name: "MetaFS Studio",
  description: "Interactive MetaFS workspace, snapshot, pin, lease, op journal, diff, and dry-run action console.",
  mimeType: STUDIO_RESOURCE_MIME,
  _meta: STUDIO_RESOURCE_META,
};

const strProp = (description, extra) => ({ type: "string", ...(description ? { description } : {}), ...extra });
const boolProp = (description) => ({ type: "boolean", ...(description ? { description } : {}) });
const propMap = (keys, factory) => Object.fromEntries(keys.map((k) => [k, factory()]));
const objSchema = (properties, required) => ({
  type: "object",
  properties,
  ...(required ? { required } : {}),
  additionalProperties: true,
});
const OVERVIEW_PROPS = {
  cwd: strProp("Absolute path inside the target repository (defaults to server cwd)."),
  include_deleted: boolProp("Include deleted workspace audit rows (`metafs ls --deleted`)."),
  toolSummary: strProp("Optional short display summary."),
};
const APP_ONLY_META = { ui: { visibility: ["app"] } };

const TOOLS = [
  {
    name: "metafs_overview",
    description:
      "Read-only aggregated MetaFS status for a repository: runs `metafs ls`, `metafs refs`, `metafs leases`, `metafs ops`, and host `git status --porcelain` in one call. Use before spawning workers or before landing worker changes to confirm host cleanliness and zero blocking leases/ops.",
    inputSchema: objSchema(OVERVIEW_PROPS),
  },
  {
    name: "metafs_prepare_worker",
    description:
      'Provision an isolated MetaFS CoW workspace for a parallel agent or `/swarm` worker (replacing `git worktree` / `workspace: "share"`). Runs `metafs create <name> --from <from> --json` and returns `work_path`, `bindings`, `warm_cache`, `trajectory` (`state_digest`, `seeds_digest`, `verified_commands`, `cost_priors`), `effects`, `recommended_subagent_call`, `recommended_swarm_call`, and a guardrail-marked `worker_brief`.',
    inputSchema: objSchema(
      {
        name: strProp("Workspace name (match the swarm worker roster name, e.g. `parser-fix`)."),
        owner_scope: strProp("Exact files, modules, or scope this worker owns."),
        done_criteria: strProp("Exact verification commands and completion conditions for this worker."),
        cwd: strProp("Absolute path inside the target repository (defaults to server cwd)."),
        from: strProp("Source tree or snapshot (default: `host`). Examples: `host`, `ws-a`, `ws-a@ckpt-2`."),
        seeds: strProp("Explicit `--seeds` value (`host`, `<ws>`, or `none`), required when `from` is a pin or raw SHA."),
        git_shim: strProp("Git shim mode embedded in the generated worker `metafs exec` instructions (default: `readonly`).", { enum: ["readonly", "off"] }),
        mode: strProp("Orchestration handoff mode for `worker_brief` (default: `subagent`).", { enum: ["subagent", "swarm"] }),
        no_snap_source: boolProp("Pass `--no-snap-source` to reject dirty source workspaces."),
        require_clean: boolProp("Pass `--require-clean` to fail if source changes during clone."),
        dry_run: boolProp("Pass `--dry-run` to preview isomorphic `effects` without mutating state."),
        toolSummary: strProp("Optional short display summary."),
      },
      ["name", "owner_scope", "done_criteria"]
    ),
  },
  {
    name: "metafs_studio",
    description:
      "Open the interactive MetaFS Studio UI to inspect live workspaces, runtime bindings, pins/refs, build-slot leases, op journal, deleted audit history, live diffs, and dry-run-confirmed actions.",
    inputSchema: objSchema(OVERVIEW_PROPS),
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
    inputSchema: objSchema({ cwd: strProp(), include_deleted: boolProp() }),
    _meta: APP_ONLY_META,
  },
  {
    name: "app_studio_diff",
    description: "App-only: compute a bounded MetaFS diff between two selectors (`from..to`).",
    inputSchema: objSchema({ cwd: strProp(), from: strProp(), to: strProp(), stat_only: boolProp() }, ["from", "to"]),
    _meta: APP_ONLY_META,
  },
  {
    name: "app_studio_action",
    description: "App-only: run an allowlisted MetaFS CLI action (with `--dry-run` preview support).",
    inputSchema: objSchema(
      {
        action: strProp(undefined, { enum: STUDIO_ACTION_LIST }),
        onto: strProp(undefined, { enum: ["head", "base"] }),
        ...propMap(["cwd", "ws", "target", "message", "branch", "pin_name"], strProp),
        ...propMap(["dry_run", "discard_changes", "snap_first", "discard_unexported", "overwrite_ref", "repair", "rebuild_cache", "purge_warm_cache"], boolProp),
      },
      ["action"]
    ),
    _meta: APP_ONLY_META,
  },
];

const send = (msg) => process.stdout.write(`${JSON.stringify(msg)}\n`);
const sendResult = (id, result) => send({ jsonrpc: "2.0", id, result });
const sendError = (id, code, message, data) =>
  send({ jsonrpc: "2.0", id, error: { code, message, ...(data !== undefined ? { data } : {}) } });
const toolJsonResult = (payload, isError = false) => ({ content: [{ type: "text", text: JSON.stringify(payload, null, 2) }], isError });
const studioResult = (structuredContent, text, isError = false) => ({ content: [{ type: "text", text }], structuredContent, isError });

function validateText(val, label, { allowWhitespaceCtrl = false, disallowLeadingDash = false, disallowDotDot = false } = {}) {
  if (typeof val !== "string" || !val.trim()) throw new Error(`\`${label}\` must be a non-empty string`);
  const s = val.trim();
  if (disallowLeadingDash && s.startsWith("-")) throw new Error(`\`${label}\` must not start with '-'`);
  if (allowWhitespaceCtrl ? /[\x00-\x08\x0b-\x1f\x7f]/.test(s) : /[\x00-\x1f\x7f]/.test(s)) {
    throw new Error(`\`${label}\` must not contain ${allowWhitespaceCtrl ? "control characters other than newline and tab" : "control characters"}`);
  }
  if (disallowDotDot && s.includes("..")) throw new Error(`\`${label}\` must not contain '..'`);
  return s;
}
const validateSafeArg = (val, label) => validateText(val, label, { disallowLeadingDash: true });
const validateBriefText = (val, label) => validateText(val, label, { allowWhitespaceCtrl: true });
const validateDiffSelector = (val, label) => validateText(val, label, { disallowLeadingDash: true, disallowDotDot: true });
const validateNonFlagMessage = (val) => validateText(val, "message", { allowWhitespaceCtrl: true, disallowLeadingDash: true });

function truncateUtf8(str, maxBytes) {
  const buf = Buffer.from(str, "utf8");
  if (buf.length <= maxBytes) return { text: str, truncated: false };
  let end = maxBytes;
  while (end > 0 && (buf[end] & 0xc0) === 0x80) end -= 1;
  return { text: buf.subarray(0, end).toString("utf8"), truncated: true };
}

const formatDisplayCommand = (cliArgs) =>
  ["metafs", ...cliArgs, "--json"].map((arg) => (/[\s"'\\]/.test(arg) ? JSON.stringify(arg) : arg)).join(" ");

function requireRepoContext(args) {
  const cwd = typeof args.cwd === "string" && args.cwd.trim() ? args.cwd.trim() : process.cwd();
  const gitRoot = findGitRoot(cwd);
  if (!gitRoot) return { ok: false, cwd, code: "NOT_A_GIT_REPO", message: `No .git ancestor found from ${cwd}` };
  const bin = resolveMetafsBin();
  if (!bin) return { ok: false, cwd, gitRoot, code: "METAFS_BIN_NOT_FOUND", message: BIN_MISSING_MSG, hint: BIN_MISSING_HINT };
  return { ok: true, cwd, gitRoot, bin };
}

const repoErrorToolResult = (ctx) =>
  toolJsonResult({ ok: false, error: ctx.code, message: ctx.message, ...(ctx.hint ? { hint: ctx.hint } : {}) }, true);

async function mapWithConcurrency(items, limit, fn) {
  const results = new Array(items.length);
  let nextIdx = 0;
  await Promise.all(
    Array.from({ length: Math.min(limit, items.length) }, async () => {
      for (let idx = nextIdx++; idx < items.length; idx = nextIdx++) results[idx] = await fn(items[idx], idx);
    })
  );
  return results;
}

function readStudioHtmlResource() {
  const envPath = typeof process.env.METAFS_STUDIO_HTML === "string" ? process.env.METAFS_STUDIO_HTML.trim() : "";
  const htmlPath = path.resolve(envPath || DEFAULT_STUDIO_HTML_PATH);
  const fail = (msg) => Object.assign(new Error(msg), { code: -32602 });
  let stat;
  try {
    stat = fs.statSync(htmlPath);
  } catch (err) {
    throw fail(`Studio HTML resource not found at ${htmlPath} (${err?.code || err?.message || err}). Build plugins/metafs/studio-ui or set METAFS_STUDIO_HTML.`);
  }
  if (!stat.isFile()) throw fail(`Studio HTML resource path is not a regular file: ${htmlPath}`);
  if (stat.size > MAX_STUDIO_HTML_BYTES) throw fail(`Studio HTML resource exceeds 10 MiB limit (${stat.size} bytes): ${htmlPath}`);
  const html = fs.readFileSync(htmlPath, "utf8");
  const byteLen = Buffer.byteLength(html, "utf8");
  if (byteLen > MAX_STUDIO_HTML_BYTES) throw fail(`Studio HTML resource exceeds 10 MiB limit (${byteLen} bytes): ${htmlPath}`);
  return html;
}

const isBlockingOp = (op) => Boolean(op && (op.status === "needs_doctor" || op.status === "in_progress" || op.status === "pending"));
const isLiveLock = (l) => Boolean(l && (l.alive_status === "alive" || l.alive_status === "indeterminate"));

const mapBaseWorkspace = (w, b = w.bindings ?? null) => ({
  name: w.name,
  node_id: w.node_id,
  state: w.state,
  work_path: w.work_path,
  slot: w.slot ?? b?.slot ?? null,
  next_seq: w.next_seq,
  unexported_changes: typeof w.export_fresh === "boolean" ? !w.export_fresh : Boolean(w.unexported_changes),
});

async function fetchRepoSnapshot(args, { allOps = false, hydrateBindings = false } = {}) {
  const ctx = requireRepoContext(args);
  if (!ctx.ok) return { ok: false, repoError: ctx };
  const includeDeleted = Boolean(args.include_deleted);
  const [lsRes, refsRes, leasesRes, opsRes, hostGit] = await Promise.all([
    runMetafsJson(includeDeleted ? ["ls", "--deleted"] : ["ls"], ctx.gitRoot, 10000),
    runMetafsJson(["refs"], ctx.gitRoot, 10000),
    runMetafsJson(["leases"], ctx.gitRoot, 10000),
    runMetafsJson(allOps ? ["ops", "--all"] : ["ops"], ctx.gitRoot, 10000),
    runGitPorcelain(ctx.gitRoot, 5000),
  ]);
  if (!lsRes.ok) {
    return { ok: false, initialized: false, git_root: ctx.gitRoot, metafs_bin: ctx.bin, host_git: hostGit, lsError: lsRes.json?.error || null, stderr: lsRes.stderr || "" };
  }
  const rawWorkspaces = Array.isArray(lsRes.json?.data?.workspaces) ? lsRes.json.data.workspaces : [];
  const workspaces = hydrateBindings
    ? await mapWithConcurrency(rawWorkspaces, SHOW_CONCURRENCY, async (w) => {
        if (w.bindings || typeof w.name !== "string" || !w.name || w.name.startsWith("-") || /[\x00-\x1f\x7f]/.test(w.name)) return w;
        const showRes = await runMetafsJson(["show", w.name], ctx.gitRoot, 10000);
        const bindings = showRes.ok && showRes.json?.data?.bindings && typeof showRes.json.data.bindings === "object" ? showRes.json.data.bindings : null;
        return bindings ? { ...w, bindings } : w;
      })
    : rawWorkspaces;
  const { refs, pins } = extractRefsAndPins(refsRes.json?.data);
  const leases = leasesRes.json?.data || null;
  const resourceLocks = Array.isArray(leases?.resource_locks) ? leases.resource_locks : [];
  const ops = Array.isArray(opsRes.json?.data?.ops) ? opsRes.json.data.ops : [];
  return {
    ok: true,
    git_root: ctx.gitRoot,
    metafs_bin: ctx.bin,
    host_git: hostGit,
    includeDeleted,
    workspaces,
    deleted: includeDeleted ? extractDeletedWorkspaces(lsRes.json?.data) : [],
    refs,
    pins,
    leases,
    activeLocksCount: resourceLocks.filter(isLiveLock).length,
    ops,
    blockingOps: ops.filter(isBlockingOp),
  };
}

const baseSnapshotEnvelope = (snap, ok = true) => ({
  ok,
  initialized: ok,
  git_root: snap.git_root,
  metafs_bin: snap.metafs_bin,
  host_git: snap.host_git,
});

const baseSnapshotSummary = (snap) => ({
  workspace_count: snap.workspaces.length,
  blocking_ops_count: snap.blockingOps.length,
  host_dirty_count: snap.host_git.dirtyCount,
  pin_count: snap.pins.length,
});

async function handleOverview(args) {
  const snap = await fetchRepoSnapshot(args);
  if (!snap.ok) {
    return snap.repoError
      ? repoErrorToolResult(snap.repoError)
      : toolJsonResult({ ...baseSnapshotEnvelope(snap, false), metafs_error: snap.lsError || { message: snap.stderr || "metafs ls failed" } }, true);
  }
  return toolJsonResult({
    ...baseSnapshotEnvelope(snap),
    summary: { ...baseSnapshotSummary(snap), active_locks_count: snap.activeLocksCount },
    workspaces: snap.workspaces.map((w) => ({ ...mapBaseWorkspace(w), ports: w.bindings?.ports || null, slots: w.slots || w.bindings?.slots || null })),
    deleted: snap.includeDeleted ? snap.deleted : undefined,
    pins: snap.pins,
    leases: snap.leases,
    blocking_ops: snap.blockingOps,
  });
}

async function buildStudioState(args) {
  const snap = await fetchRepoSnapshot(args, { allOps: true, hydrateBindings: true });
  if (!snap.ok) {
    return snap.repoError
      ? { ok: false, ...(snap.repoError.code === "NOT_A_GIT_REPO" ? { initialized: false } : {}), error: snap.repoError.code, message: snap.repoError.message }
      : { ...baseSnapshotEnvelope(snap, false), error: snap.lsError?.code || "METAFS_LS_FAILED", message: snap.lsError?.message || snap.stderr || "metafs ls failed" };
  }
  return {
    ...baseSnapshotEnvelope(snap),
    summary: baseSnapshotSummary(snap),
    workspaces: snap.workspaces.map((w) => {
      const b = w.bindings ?? null;
      const pool = b?.port_pool && typeof b.port_pool === "object" ? b.port_pool : null;
      return {
        ...mapBaseWorkspace(w, b),
        namespace: b?.namespace ?? null,
        port_base: b?.port_base ?? pool?.base ?? null,
        port_stride: pool?.stride ?? null,
        base_commit_sha: w.base_commit_sha ?? null,
        cursor_commit_sha: w.cursor_commit_sha ?? null,
        ports: b?.ports && typeof b.ports === "object" ? b.ports : {},
        dirs: b?.dirs && typeof b.dirs === "object" ? b.dirs : {},
      };
    }),
    deleted: snap.deleted,
    pins: snap.pins,
    refs: snap.refs,
    leases: snap.leases ?? { global_max_jobs: 0, used_pooled_jobs: 0, leases: [], resource_locks: [] },
    ops: snap.ops,
    blocking_ops: snap.blockingOps,
  };
}

function summarizeStudioState(state) {
  if (!state.ok) return `MetaFS Studio error (${state.error || "ERROR"}): ${state.message || "failed to load state"}`;
  const repoName = path.basename(state.git_root || "") || state.git_root || "repo";
  const dirtyCount = state.host_git?.dirtyCount;
  const dirtyLabel = typeof dirtyCount === "number" ? (dirtyCount === 0 ? "host clean" : `${dirtyCount} host dirty`) : "host status unknown";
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
  const diffErr = (from, to, error) => {
    const payload = { ok: false, from, to, quadrant: null, files_changed: 0, additions: 0, deletions: 0, patch: "", truncated: false, error };
    return studioResult(payload, JSON.stringify(payload), true);
  };
  let from, to;
  try {
    from = validateDiffSelector(args.from, "from");
    to = validateDiffSelector(args.to, "to");
  } catch (err) {
    return diffErr(typeof args.from === "string" ? args.from : "", typeof args.to === "string" ? args.to : "", String(err?.message || err));
  }
  const ctx = requireRepoContext(args);
  if (!ctx.ok) return diffErr(from, to, ctx.message);

  const cliArgs = args.stat_only === true ? ["diff", `${from}..${to}`, "--stat"] : ["diff", `${from}..${to}`];
  const res = await runMetafsJson(cliArgs, ctx.gitRoot, 30000);
  if (!res.ok || !res.json?.ok) return diffErr(from, to, res.json?.error?.message || res.stderr || "metafs diff failed");

  const data = res.json.data || {};
  const { text: patch, truncated } = truncateUtf8(typeof data.patch === "string" ? data.patch : "", MAX_DIFF_PATCH_BYTES);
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

const pushBoolFlags = (cliArgs, args, pairs) => {
  for (const [key, flag] of pairs) if (args[key] === true) cliArgs.push(flag);
};

function buildStudioActionArgs(args) {
  const action = typeof args.action === "string" ? args.action.trim() : "";
  if (!ALLOWED_STUDIO_ACTIONS.has(action)) throw new Error(`Invalid action \`${action}\`; allowed: ${STUDIO_ACTION_LIST.join(", ")}`);
  const cliArgs = [];
  if (action === "snap") {
    cliArgs.push("snap", validateSafeArg(args.ws, "ws"), "-m", validateNonFlagMessage(args.message));
  } else if (action === "restore") {
    if (args.discard_changes === true && args.snap_first === true) throw new Error("`discard_changes` and `snap_first` are mutually exclusive");
    cliArgs.push("restore", validateSafeArg(args.ws, "ws"), validateSafeArg(args.target, "target"));
    pushBoolFlags(cliArgs, args, [["discard_changes", "--discard-changes"], ["snap_first", "--snap-first"]]);
  } else if (action === "export") {
    const target = typeof args.ws === "string" && args.ws.trim() ? validateSafeArg(args.ws, "ws") : validateSafeArg(args.target, "ws");
    cliArgs.push("export", target, "--branch", validateSafeArg(args.branch, "branch"), "-m", validateNonFlagMessage(args.message));
    if (args.onto !== undefined && args.onto !== null && args.onto !== "") {
      if (typeof args.onto !== "string" || !ALLOWED_EXPORT_ONTO.has(args.onto)) throw new Error("`onto` must be 'head' or 'base'");
      cliArgs.push("--onto", args.onto);
    }
    pushBoolFlags(cliArgs, args, [["overwrite_ref", "--overwrite-ref"]]);
  } else if (action === "rm") {
    cliArgs.push("rm", validateSafeArg(args.ws, "ws"));
    pushBoolFlags(cliArgs, args, [["discard_unexported", "--discard-unexported"]]);
  } else if (action === "pin") {
    cliArgs.push("pin", validateSafeArg(args.target, "target"), validateSafeArg(args.pin_name, "pin_name"));
    pushBoolFlags(cliArgs, args, [["overwrite_ref", "--overwrite-ref"]]);
  } else if (action === "unpin") {
    cliArgs.push("unpin", validateSafeArg(args.pin_name, "pin_name"));
  } else if (action === "doctor") {
    cliArgs.push("sys", "doctor");
    pushBoolFlags(cliArgs, args, [["repair", "--repair"], ["rebuild_cache", "--rebuild-cache"]]);
  } else if (action === "gc") {
    cliArgs.push("sys", "gc");
    pushBoolFlags(cliArgs, args, [["purge_warm_cache", "--purge-warm-cache"]]);
  }
  pushBoolFlags(cliArgs, args, [["dry_run", "--dry-run"]]);
  return cliArgs;
}

async function handleAppStudioAction(args) {
  const dryRun = args.dry_run === true;
  const actionErr = (command, code, message) => {
    const payload = { ok: false, command, dry_run: dryRun, op_id: null, data: null, effects: null, error: { code, message, retryable: false, hint: "" }, warnings: [] };
    return studioResult(payload, JSON.stringify(payload), true);
  };
  let cliArgs;
  try {
    cliArgs = buildStudioActionArgs(args);
  } catch (err) {
    return actionErr(null, "INVALID_ARGS", String(err?.message || err));
  }
  const command = formatDisplayCommand(cliArgs);
  const ctx = requireRepoContext(args);
  if (!ctx.ok) return actionErr(command, ctx.code, ctx.message);

  const res = await runMetafsJson(cliArgs, ctx.gitRoot, 60000);
  const json = res.json;
  const ok = Boolean(res.ok && json?.ok);
  const payload = {
    ok,
    command,
    dry_run: Boolean(json?.dry_run ?? dryRun),
    op_id: json?.op_id ?? null,
    data: json?.data ?? null,
    effects: json?.effects ?? null,
    error: ok ? null : json?.error || { code: "COMMAND_FAILED", message: res.stderr || "MetaFS action failed", retryable: false, hint: "" },
    warnings: Array.isArray(json?.warnings) ? json.warnings : [],
  };
  return studioResult(payload, JSON.stringify(payload), !ok);
}

async function handlePrepareWorker(args) {
  let name, ownerScope, doneCriteria, from, seeds = null;
  try {
    name = validateSafeArg(args.name, "name");
    ownerScope = validateBriefText(args.owner_scope, "owner_scope");
    doneCriteria = validateBriefText(args.done_criteria, "done_criteria");
    from = typeof args.from === "string" && args.from.trim() ? validateSafeArg(args.from, "from") : "host";
    if (typeof args.seeds === "string" && args.seeds.trim()) seeds = validateSafeArg(args.seeds, "seeds");
  } catch (err) {
    return toolJsonResult({ ok: false, error: "INVALID_ARGS", message: String(err.message || err) }, true);
  }
  const ctx = requireRepoContext(args);
  if (!ctx.ok) return repoErrorToolResult(ctx);

  const gitShim = args.git_shim === "off" ? "off" : "readonly";
  const mode = args.mode === "swarm" ? "swarm" : "subagent";
  const cliArgs = ["create", name, "--from", from];
  if (seeds !== null) cliArgs.push("--seeds", seeds);
  if (args.no_snap_source === true) cliArgs.push("--no-snap-source");
  if (args.require_clean === true) cliArgs.push("--require-clean");
  if (args.dry_run === true) cliArgs.push("--dry-run");

  const res = await runMetafsJson(cliArgs, ctx.gitRoot, 60000);
  if (!res.ok || !res.json?.ok) {
    return toolJsonResult(
      { ok: false, git_root: ctx.gitRoot, metafs_bin: ctx.bin, command: `metafs ${cliArgs.join(" ")} --json`, exit_code: res.exitCode, response: res.json, stderr: res.stderr || undefined },
      true
    );
  }
  const data = res.json.data || {};
  const isDryRun = Boolean(res.json.dry_run);
  const statusRes = isDryRun ? null : await runMetafsJson(["status", name], ctx.gitRoot, 3000, { METAFS_GIT_SHIM_MODE: gitShim });
  const rawHere = statusRes?.ok ? (statusRes.json?.data?.here ?? null) : null;
  const trajectory = rawHere && typeof rawHere === "object" ? { seeds_digest: null, ...rawHere } : null;
  const workPath = data.work_path || `<dry-run:${name}/work>`;
  return toolJsonResult({
    ok: true,
    dry_run: isDryRun,
    op_id: res.json.op_id ?? null,
    node_id: data.node_id ?? null,
    name,
    work_path: workPath,
    bindings: data.bindings ?? null,
    warm_cache: data.warm_cache ?? null,
    trajectory,
    effects: res.json.effects ?? null,
    warnings: res.json.warnings ?? [],
    recommended_subagent_call: { TypeName: "self", Workspace: "inherit" },
    recommended_swarm_call: { action: "add", name, workspace: "inherit" },
    worker_brief: buildWorkerBrief({
      name,
      nodeId: data.node_id || "",
      hostRoot: ctx.gitRoot,
      workPath,
      bindings: data.bindings || null,
      warmCache: data.warm_cache ?? null,
      trajectory,
      ownerScope,
      doneCriteria,
      gitShim,
      mode,
      metafsBin: "metafs",
    }),
  });
}

const TOOL_HANDLERS = {
  metafs_overview: handleOverview,
  metafs_prepare_worker: handlePrepareWorker,
  metafs_studio: handleStudio,
  app_studio_state: handleAppStudioState,
  app_studio_diff: handleAppStudioDiff,
  app_studio_action: handleAppStudioAction,
};

async function handleRequest(msg) {
  const { id, method, params } = msg;
  if (method === "notifications/initialized" || method === "notifications/cancelled" || id === undefined) return;
  try {
    if (method === "initialize") {
      const reqVer = params?.protocolVersion;
      sendResult(id, {
        protocolVersion: SUPPORTED_PROTOCOL_VERSIONS.has(reqVer) ? reqVer : "2025-03-26",
        capabilities: { tools: {}, resources: {} },
        serverInfo: SERVER_INFO,
      });
    } else if (method === "ping") {
      sendResult(id, {});
    } else if (method === "resources/list") {
      sendResult(id, { resources: [STUDIO_RESOURCE] });
    } else if (method === "resources/read") {
      if (params?.uri !== STUDIO_RESOURCE_URI) return sendError(id, -32602, `Unknown resource URI: ${params?.uri}`);
      try {
        sendResult(id, { contents: [{ uri: STUDIO_RESOURCE_URI, mimeType: STUDIO_RESOURCE_MIME, text: readStudioHtmlResource(), _meta: STUDIO_RESOURCE_META }] });
      } catch (err) {
        sendError(id, err?.code || -32602, String(err?.message || err));
      }
    } else if (method === "tools/list") {
      sendResult(id, { tools: TOOLS });
    } else if (method === "tools/call") {
      const handler = TOOL_HANDLERS[params?.name];
      if (!handler) return sendError(id, -32602, `Unknown tool: ${params?.name}`);
      sendResult(id, await handler(params?.arguments || {}));
    } else {
      sendError(id, -32601, `Method not found: ${method}`);
    }
  } catch (err) {
    sendError(id, -32603, String(err?.message || err));
  }
}

readline.createInterface({ input: process.stdin, crlfDelay: Infinity }).on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let msg;
  try {
    msg = JSON.parse(trimmed);
  } catch (err) {
    return sendError(null, -32700, `Parse error: ${String(err?.message || err)}`);
  }
  handleRequest(msg).catch((err) => {
    if (msg?.id !== undefined) sendError(msg.id, -32603, String(err?.message || err));
  });
});
