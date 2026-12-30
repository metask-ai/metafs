import {
  App,
  applyDocumentTheme,
  applyHostStyleVariables,
} from "@modelcontextprotocol/ext-apps";

type Workspace = {
  name: string;
  node_id: string;
  state: string;
  work_path: string;
  slot: number | null;
  namespace?: string | null;
  port_base?: number | null;
  port_stride?: number | null;
  next_seq?: number;
  unexported_changes?: boolean;
  base_commit_sha?: string;
  cursor_commit_sha?: string;
  ports?: Record<string, unknown> | null;
  dirs?: Record<string, unknown> | null;
};

type PinItem = {
  pin_name?: string;
  name?: string;
  ref?: string;
  sha?: string;
  node_id?: string | null;
  seq?: number | null;
};

type RefItem = {
  ref?: string;
  sha?: string;
  kind?: string;
  node_id?: string | null;
  seq?: number | null;
  pin_name?: string | null;
  transient?: boolean;
};

type LeaseItem = {
  slot_id?: number;
  node_id?: string | null;
  owner_token?: string | null;
  workspace_name?: string | null;
  holder_pid?: number;
  holder_pgid?: number;
  jobs_granted?: number;
  lease_mode?: string;
  acquired_at_ms?: number;
  alive_status?: string;
  ledger?: string;
  command?: string;
};

type ResourceLockItem = {
  lock_id?: number;
  resource_name?: string;
  count_granted?: number;
  capacity_hint?: number;
  owner_token?: string | null;
  workspace_name?: string | null;
  holder_pid?: number;
  holder_pgid?: number;
  acquired_at_ms?: number;
  alive_status?: string;
  ledger?: string;
};

type OpItem = {
  op_id?: string;
  node_id?: string | null;
  op_type?: string;
  step?: string;
  status?: string;
  pid?: number;
  alive_status?: string;
  started_at_ms?: number;
  updated_at_ms?: number;
  error_message?: string | null;
};

type DeletedWorkspace = {
  node_id?: string;
  name?: string;
  origin_kind?: string;
  origin_source_name?: string | null;
  origin_commit_sha?: string | null;
  last_export_ref?: string | null;
  last_export_sha?: string | null;
  born_dirty?: boolean;
  discarded_unexported?: boolean;
  slot_released?: boolean;
  created_at_ms?: number;
  deleted_at_ms?: number;
  deleted_by_op_id?: string | null;
};

type StudioState = {
  ok: boolean;
  initialized?: boolean;
  git_root?: string;
  metafs_bin?: string;
  host_git?: { ok: boolean; dirtyCount: number | null; sample: string[] };
  summary?: {
    workspace_count: number;
    blocking_ops_count: number;
    host_dirty_count: number | null;
    pin_count: number;
  };
  workspaces?: Workspace[];
  deleted?: DeletedWorkspace[];
  pins?: Array<PinItem | string>;
  refs?: { refs?: RefItem[] } | RefItem[] | Record<string, unknown> | null;
  leases?: {
    global_max_jobs?: number;
    used_pooled_jobs?: number;
    leases?: LeaseItem[];
    resource_locks?: ResourceLockItem[];
  } | null;
  ops?: OpItem[] | { ops?: OpItem[] };
  blocking_ops?: OpItem[];
  error?: string;
  message?: string;
};

type DiffResult = {
  ok: boolean;
  from: string;
  to: string;
  quadrant?: string;
  files_changed?: number;
  additions?: number;
  deletions?: number;
  patch?: string;
  truncated?: boolean;
  error?: string;
};

type ActionVerb =
  | "snap"
  | "restore"
  | "export"
  | "rm"
  | "pin"
  | "unpin"
  | "doctor"
  | "gc";

type ActionEffects = {
  snapshots_created?: Array<{
    sha?: string;
    node_id?: string;
    seq?: number;
    kind?: string;
    reason?: string;
  }>;
  refs_written?: Array<{
    ref?: string;
    old_sha?: string | null;
    new_sha?: string | null;
  }>;
  refs_deleted?: Array<{
    ref?: string;
    old_sha?: string | null;
  }>;
  workspaces_mutated?: Array<{
    node_id?: string;
    name?: string;
    action?: string;
  }>;
  facets_touched?: string[];
  runtime_paths?: string[];
  degradations?: Array<{ code?: string; message?: string }>;
};

type ActionResult = {
  ok: boolean;
  command?: string;
  dry_run?: boolean;
  op_id?: string | null;
  data?: unknown;
  effects?: ActionEffects | null;
  error?: string | { code?: string; message?: string } | null;
  warnings?: Array<string | { code?: string; message?: string }>;
};

type TabId = "workspaces" | "pins" | "leases" | "deleted";

type ActionModalState = {
  action: ActionVerb;
  ws: string;
  target: string;
  message: string;
  branch: string;
  onto: "head" | "base";
  pin_name: string;
  discard_changes: boolean;
  snap_first: boolean;
  discard_unexported: boolean;
  overwrite_ref: boolean;
  repair: boolean;
  rebuild_cache: boolean;
  purge_warm_cache: boolean;
  previewKey: string | null;
  previewResult: ActionResult | null;
  executeResult: ActionResult | null;
  loading: boolean;
  phase: "form" | "previewing" | "executing" | "done";
};

type DiffDrawerState = {
  open: boolean;
  from: string;
  to: string;
  statOnly: boolean;
  loading: boolean;
  result: DiffResult | null;
};

type ToolResultLike = {
  content?: Array<{ type?: string; text?: string }>;
  structuredContent?: unknown;
  isError?: boolean;
};

const app = new App({ name: "MetaFS Studio", version: "2.0.1" }, {});

let state: StudioState | null = null;
let lastCwd: string | undefined;
let activeTab: TabId = "workspaces";
let deletedLoaded = false;
let deletedLoading = false;
let loadingState = false;
let hasInitialResult = false;
let canAttachContext = false;
let canSendMessage = false;
let canCallServerTools = true;
let toastMsg: { text: string; kind: "ok" | "err" | "info" } | null = null;
let toastTimer: ReturnType<typeof setTimeout> | null = null;
let refsExpanded = true;

let diffDrawer: DiffDrawerState = {
  open: false,
  from: "",
  to: "",
  statOnly: false,
  loading: false,
  result: null,
};

let modal: ActionModalState | null = null;

// --- DOM helpers (XSS-safe: never interpolates untrusted strings into innerHTML) ---

function h<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  attrs?: Record<string, string | boolean | undefined | null> | null,
  ...children: Array<Node | string | null | undefined | false>
): HTMLElementTagNameMap[K] {
  const el = document.createElement(tag);
  if (attrs) {
    for (const [k, v] of Object.entries(attrs)) {
      if (v === undefined || v === null || v === false) continue;
      if (k === "className") {
        el.className = String(v);
      } else if (v === true) {
        el.setAttribute(k, "");
      } else {
        el.setAttribute(k, String(v));
      }
    }
  }
  for (const child of children) {
    if (child === null || child === undefined || child === false) continue;
    el.appendChild(typeof child === "string" ? document.createTextNode(child) : child);
  }
  return el;
}

const SVG_NS = "http://www.w3.org/2000/svg";

function svgIcon(paths: string[], cls = ""): SVGSVGElement {
  const svg = document.createElementNS(SVG_NS, "svg");
  svg.setAttribute("viewBox", "0 0 16 16");
  svg.setAttribute("fill", "none");
  svg.setAttribute("stroke", "currentColor");
  svg.setAttribute("stroke-width", "1.5");
  svg.setAttribute("stroke-linecap", "round");
  svg.setAttribute("stroke-linejoin", "round");
  if (cls) svg.setAttribute("class", cls);
  for (const d of paths) {
    const p = document.createElementNS(SVG_NS, "path");
    p.setAttribute("d", d);
    svg.appendChild(p);
  }
  return svg;
}

function brandLogo(): SVGSVGElement {
  const svg = document.createElementNS(SVG_NS, "svg");
  svg.setAttribute("viewBox", "0 0 128 128");
  svg.setAttribute("fill", "none");
  svg.setAttribute("class", "brand-mark");

  const add = (tag: string, attrs: Record<string, string>) => {
    const node = document.createElementNS(SVG_NS, tag);
    for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v);
    svg.appendChild(node);
  };
  add("rect", {
    x: "10",
    y: "10",
    width: "108",
    height: "108",
    rx: "22",
    fill: "#0F172A",
    stroke: "#38BDF8",
    "stroke-width": "6",
  });
  add("path", {
    d: "M34 42H94M34 42V86M64 42V86M94 42V66",
    stroke: "#38BDF8",
    "stroke-width": "8",
    "stroke-linecap": "round",
    "stroke-linejoin": "round",
  });
  add("circle", { cx: "34", cy: "42", r: "8", fill: "#F8FAFC" });
  add("circle", { cx: "64", cy: "42", r: "8", fill: "#F8FAFC" });
  add("circle", { cx: "94", cy: "42", r: "8", fill: "#F8FAFC" });
  add("circle", { cx: "34", cy: "86", r: "8", fill: "#22C55E" });
  add("circle", { cx: "64", cy: "86", r: "8", fill: "#38BDF8" });
  add("path", {
    d: "M84 74L94 86L104 74",
    stroke: "#F59E0B",
    "stroke-width": "7",
    "stroke-linecap": "round",
    "stroke-linejoin": "round",
  });
  return svg;
}

function shortId(val: string | null | undefined, head = 7, tail = 4): string {
  if (!val) return "—";
  if (val.length <= head + tail + 1) return val;
  return `${val.slice(0, head)}…${val.slice(-tail)}`;
}

function shortSha(val: string | null | undefined): string {
  if (!val) return "—";
  return val.slice(0, 7);
}

function basenameOf(p: string | undefined): string {
  if (!p) return "MetaFS";
  const clean = p.replace(/\/+$/, "");
  const idx = clean.lastIndexOf("/");
  return idx >= 0 ? clean.slice(idx + 1) || clean : clean;
}

function formatTime(ms: number | undefined): string {
  if (typeof ms !== "number" || !Number.isFinite(ms) || ms <= 0) return "—";
  const d = new Date(ms);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}

function formatPortValue(v: unknown): string {
  if (v && typeof v === "object" && "value" in (v as Record<string, unknown>)) {
    return String((v as Record<string, unknown>).value);
  }
  return String(v);
}

function extractErrorText(err: ActionResult["error"]): string {
  if (!err) return "";
  if (typeof err === "string") return err;
  if (err.code && err.message) return `${err.code}: ${err.message}`;
  return err.message || err.code || JSON.stringify(err);
}

function formatWarning(w: string | { code?: string; message?: string }): string {
  if (typeof w === "string") return w;
  if (w.code && w.message) return `${w.code}: ${w.message}`;
  return w.message || w.code || JSON.stringify(w);
}

function showToast(text: string, kind: "ok" | "err" | "info" = "info"): void {
  toastMsg = { text, kind };
  if (toastTimer) clearTimeout(toastTimer);
  toastTimer = setTimeout(() => {
    toastMsg = null;
    render();
  }, 3200);
  render();
}

function parseStructured<T>(res: ToolResultLike | null | undefined): T | null {
  if (!res) return null;
  if (res.structuredContent && typeof res.structuredContent === "object") {
    return res.structuredContent as T;
  }
  const text = res.content?.find((c) => typeof c?.text === "string")?.text;
  if (text) {
    try {
      return JSON.parse(text) as T;
    } catch {
      return null;
    }
  }
  return null;
}

function extractPins(): PinItem[] {
  if (!state) return [];
  if (Array.isArray(state.pins) && state.pins.length > 0) {
    return state.pins.map((p) => {
      if (typeof p === "string") {
        const clean = p.replace(/^refs\/metafs\/pins\//, "");
        return { pin_name: clean, ref: p };
      }
      return p;
    });
  }
  const rawRefs = extractRawRefs();
  return rawRefs
    .filter((r) => r.kind === "pin" || (r.ref && r.ref.startsWith("refs/metafs/pins/")))
    .map((r) => ({
      pin_name: r.pin_name || (r.ref || "").replace(/^refs\/metafs\/pins\//, ""),
      ref: r.ref,
      sha: r.sha,
      node_id: r.node_id,
      seq: r.seq,
    }));
}

function extractRawRefs(): RefItem[] {
  const r = state?.refs;
  if (!r) return [];
  if (Array.isArray(r)) return r;
  if (typeof r === "object" && Array.isArray((r as { refs?: RefItem[] }).refs)) {
    return (r as { refs: RefItem[] }).refs;
  }
  return [];
}

function extractOps(): OpItem[] {
  const map = new Map<string, OpItem>();
  const rawOps = state?.ops;
  const list = Array.isArray(rawOps)
    ? rawOps
    : rawOps && typeof rawOps === "object" && Array.isArray(rawOps.ops)
      ? rawOps.ops
      : [];
  const blocking = Array.isArray(state?.blocking_ops) ? state.blocking_ops : [];
  for (const op of [...blocking, ...list]) {
    const key = op.op_id || `${op.op_type}-${op.node_id}-${op.started_at_ms}`;
    if (!map.has(key)) map.set(key, op);
  }
  const arr = Array.from(map.values());
  const rank = (s: string | undefined) => {
    if (s === "needs_doctor") return 0;
    if (s === "in_progress" || s === "pending") return 1;
    return 2;
  };
  arr.sort((a, b) => rank(a.status) - rank(b.status) || (b.updated_at_ms ?? 0) - (a.updated_at_ms ?? 0));
  return arr;
}

function getBlockingOps(): OpItem[] {
  if (Array.isArray(state?.blocking_ops)) return state.blocking_ops;
  return extractOps().filter(
    (o) => o.status === "needs_doctor" || o.status === "in_progress" || o.status === "pending"
  );
}

function buildActionPayload(m: ActionModalState, dryRun: boolean): Record<string, unknown> {
  const payload: Record<string, unknown> = {
    action: m.action,
    dry_run: dryRun,
  };
  if (lastCwd) payload.cwd = lastCwd;

  switch (m.action) {
    case "snap":
      payload.ws = m.ws;
      payload.message = m.message.trim();
      break;
    case "restore":
      payload.ws = m.ws;
      payload.target = m.target.trim();
      if (m.discard_changes) payload.discard_changes = true;
      if (m.snap_first) payload.snap_first = true;
      break;
    case "export":
      payload.ws = m.ws;
      payload.branch = m.branch.trim();
      payload.message = m.message.trim();
      payload.onto = m.onto;
      if (m.overwrite_ref) payload.overwrite_ref = true;
      break;
    case "rm":
      payload.ws = m.ws;
      if (m.discard_unexported) payload.discard_unexported = true;
      break;
    case "pin":
      payload.target = m.target.trim();
      payload.pin_name = m.pin_name.trim();
      if (m.overwrite_ref) payload.overwrite_ref = true;
      break;
    case "unpin":
      payload.pin_name = m.pin_name.trim();
      break;
    case "doctor":
      if (m.repair) payload.repair = true;
      if (m.rebuild_cache) payload.rebuild_cache = true;
      break;
    case "gc":
      if (m.purge_warm_cache) payload.purge_warm_cache = true;
      break;
  }
  return payload;
}

function computeFormKey(m: ActionModalState): string {
  return JSON.stringify(buildActionPayload(m, true));
}

function validateModalInputs(m: ActionModalState): string | null {
  switch (m.action) {
    case "snap":
      if (!m.ws.trim()) return "Workspace name is required.";
      if (!m.message.trim()) return "Snapshot message is required.";
      return null;
    case "rm":
      return m.ws.trim() ? null : "Workspace name is required.";
    case "restore":
      if (!m.ws.trim()) return "Workspace name is required.";
      if (!m.target.trim()) return "Restore target is required (e.g. ws@base, ws@cursor, ws@tip, ws@ckpt-1, pin:name, or SHA).";
      if (m.discard_changes && m.snap_first) return "Choose either --discard-changes or --snap-first, not both.";
      return null;
    case "export":
      if (!m.ws.trim()) return "Workspace name is required.";
      if (!m.branch.trim()) return "Target branch name is required.";
      if (!m.message.trim()) return "Commit message is required.";
      return null;
    case "pin":
      if (!m.target.trim()) return "Pin target is required.";
      if (!m.pin_name.trim()) return "Pin name is required.";
      return null;
    case "unpin":
      return m.pin_name.trim() ? null : "Pin name is required.";
    case "doctor":
    case "gc":
      return null;
  }
}

// --- Server calls ---

async function refreshState(opts: { includeDeleted?: boolean; silent?: boolean } = {}): Promise<void> {
  const wantDeleted = opts.includeDeleted ?? deletedLoaded;
  if (!canCallServerTools) return;
  if (wantDeleted) deletedLoading = true;
  if (!opts.silent) loadingState = true;
  render();
  try {
    const args: Record<string, unknown> = {};
    if (lastCwd) args.cwd = lastCwd;
    if (wantDeleted) args.include_deleted = true;
    const raw = (await app.callServerTool({
      name: "app_studio_state",
      arguments: args,
    })) as ToolResultLike;
    const parsed = parseStructured<StudioState>(raw);
    if (parsed) {
      state = parsed;
      if (parsed.git_root) lastCwd = parsed.git_root;
      if (wantDeleted && parsed.ok) deletedLoaded = true;
    } else if (!opts.silent) {
      showToast("Failed to parse app_studio_state response", "err");
    }
  } catch (err) {
    if (!opts.silent) {
      showToast(`Refresh failed: ${String((err as Error)?.message || err)}`, "err");
    }
  } finally {
    loadingState = false;
    deletedLoading = false;
    render();
  }
}

async function runDiff(): Promise<void> {
  const from = diffDrawer.from.trim();
  const to = diffDrawer.to.trim();
  if (!from || !to) {
    diffDrawer.result = { ok: false, from, to, error: "Both 'from' and 'to' targets are required." };
    render();
    return;
  }
  diffDrawer.loading = true;
  diffDrawer.result = null;
  render();
  try {
    const args: Record<string, unknown> = { from, to, stat_only: diffDrawer.statOnly };
    if (lastCwd) args.cwd = lastCwd;
    const raw = (await app.callServerTool({
      name: "app_studio_diff",
      arguments: args,
    })) as ToolResultLike;
    const parsed = parseStructured<DiffResult>(raw);
    diffDrawer.result = parsed || {
      ok: false,
      from,
      to,
      error: "Failed to parse app_studio_diff response.",
    };
  } catch (err) {
    diffDrawer.result = {
      ok: false,
      from,
      to,
      error: String((err as Error)?.message || err),
    };
  } finally {
    diffDrawer.loading = false;
    render();
  }
}

async function runModalDryRun(): Promise<void> {
  if (!modal) return;
  const errMsg = validateModalInputs(modal);
  if (errMsg) {
    modal.previewResult = { ok: false, dry_run: true, error: errMsg };
    modal.previewKey = null;
    render();
    return;
  }
  const snap = modal;
  const key = computeFormKey(snap);
  snap.loading = true;
  snap.phase = "previewing";
  snap.previewResult = null;
  snap.executeResult = null;
  snap.previewKey = null;
  render();
  try {
    const raw = (await app.callServerTool({
      name: "app_studio_action",
      arguments: buildActionPayload(snap, true),
    })) as ToolResultLike;
    if (modal !== snap) return;
    const parsed = parseStructured<ActionResult>(raw) || {
      ok: false,
      dry_run: true,
      error: "Failed to parse dry-run response.",
    };
    snap.previewResult = parsed;
    snap.previewKey = parsed.ok ? key : null;
  } catch (err) {
    if (modal !== snap) return;
    snap.previewResult = {
      ok: false,
      dry_run: true,
      error: String((err as Error)?.message || err),
    };
    snap.previewKey = null;
  } finally {
    if (modal === snap) {
      snap.loading = false;
      snap.phase = "form";
      render();
    }
  }
}

async function runModalExecute(): Promise<void> {
  if (!modal) return;
  const snap = modal;
  const key = computeFormKey(snap);
  if (!snap.previewResult?.ok || snap.previewKey !== key) return;

  snap.loading = true;
  snap.phase = "executing";
  render();
  try {
    const raw = (await app.callServerTool({
      name: "app_studio_action",
      arguments: buildActionPayload(snap, false),
    })) as ToolResultLike;
    if (modal !== snap) return;
    const parsed = parseStructured<ActionResult>(raw) || {
      ok: false,
      dry_run: false,
      error: "Failed to parse execution response.",
    };
    snap.executeResult = parsed;
    snap.phase = "done";
    snap.previewKey = null;
    if (parsed.ok) {
      showToast(`${snap.action} executed${parsed.op_id ? ` (${shortId(parsed.op_id, 8, 4)})` : ""}`, "ok");
    } else {
      showToast(`${snap.action} failed`, "err");
    }
  } catch (err) {
    if (modal !== snap) return;
    snap.executeResult = {
      ok: false,
      dry_run: false,
      error: String((err as Error)?.message || err),
    };
    snap.phase = "done";
  } finally {
    if (modal === snap) {
      snap.loading = false;
      render();
    }
    void refreshState({ includeDeleted: deletedLoaded, silent: true });
  }
}

async function attachWorkspaceContext(ws: Workspace): Promise<void> {
  if (!canAttachContext) return;
  const lines = [
    `MetaFS Workspace: ${ws.name} (${ws.node_id})`,
    `State: ${ws.state} | work_path: ${ws.work_path}`,
    `Slot: ${ws.slot ?? "none"} | Namespace: ${ws.namespace ?? "n/a"} | Next seq: ${ws.next_seq ?? "?"}`,
    `Unexported changes: ${ws.unexported_changes ? "yes" : "no"}`,
  ];
  if (typeof ws.port_base === "number" && typeof ws.port_stride === "number") {
    lines.push(`Port range: ${ws.port_base}..${ws.port_base + ws.port_stride - 1}`);
  }
  if (ws.ports && Object.keys(ws.ports).length > 0) {
    lines.push(
      `Allocated ports: ${Object.entries(ws.ports)
        .map(([k, v]) => `${k}=${formatPortValue(v)}`)
        .join(", ")}`
    );
  }
  try {
    await app.updateModelContext({
      content: [
        {
          type: "text",
          text: lines.join("\n"),
          _meta: {
            "com.google.antigravity/ui": {
              label: `ws:${ws.name}`,
              description: `${ws.work_path} (slot=${ws.slot ?? "none"})`,
            },
          },
        } as { type: "text"; text: string },
      ],
    });
    showToast(`Attached ${ws.name} to next message`, "ok");
  } catch (err) {
    showToast(`Attach failed: ${String((err as Error)?.message || err)}`, "err");
  }
}

async function attachDiffContext(diff: DiffResult): Promise<void> {
  if (!canAttachContext) return;
  const header = `MetaFS Diff: ${diff.from}..${diff.to} (quadrant=${diff.quadrant ?? "?"}, files=${diff.files_changed ?? 0}, +${diff.additions ?? 0}/-${diff.deletions ?? 0}${diff.truncated ? ", truncated" : ""})`;
  const body = diff.patch ? `\n\n\`\`\`diff\n${diff.patch.slice(0, 12000)}\n\`\`\`` : "";
  try {
    await app.updateModelContext({
      content: [
        {
          type: "text",
          text: header + body,
          _meta: {
            "com.google.antigravity/ui": {
              label: `diff:${diff.from}..${diff.to}`,
              description: `${diff.files_changed ?? 0} files (+${diff.additions ?? 0}/-${diff.deletions ?? 0})`,
            },
          },
        } as { type: "text"; text: string },
      ],
    });
    showToast(`Attached diff ${diff.from}..${diff.to}`, "ok");
  } catch (err) {
    showToast(`Attach failed: ${String((err as Error)?.message || err)}`, "err");
  }
}

async function sendDoctorMessage(blockingCount: number): Promise<void> {
  if (!canSendMessage) return;
  try {
    await app.sendMessage({
      role: "user",
      content: [
        {
          type: "text",
          text: `There are ${blockingCount} blocking MetaFS ops in ${state?.git_root || "this repository"}. Inspect them with metafs_overview / metafs ops and recommend whether to run metafs sys doctor --repair.`,
        },
      ],
    });
    showToast("Sent diagnosis prompt to conversation", "ok");
  } catch (err) {
    showToast(`Send failed: ${String((err as Error)?.message || err)}`, "err");
  }
}

function openActionModal(action: ActionVerb, defaults: Partial<ActionModalState> = {}): void {
  modal = {
    action,
    ws: defaults.ws ?? "",
    target: defaults.target ?? "",
    message: defaults.message ?? "",
    branch: defaults.branch ?? "",
    onto: defaults.onto ?? "head",
    pin_name: defaults.pin_name ?? "",
    discard_changes: defaults.discard_changes ?? false,
    snap_first: defaults.snap_first ?? false,
    discard_unexported: defaults.discard_unexported ?? false,
    overwrite_ref: defaults.overwrite_ref ?? false,
    repair: defaults.repair ?? false,
    rebuild_cache: defaults.rebuild_cache ?? false,
    purge_warm_cache: defaults.purge_warm_cache ?? false,
    previewKey: null,
    previewResult: null,
    executeResult: null,
    loading: false,
    phase: "form",
  };
  render();
}

function openDiffDrawer(wsName: string): void {
  diffDrawer = {
    open: true,
    from: `${wsName}@base`,
    to: wsName,
    statOnly: false,
    loading: false,
    result: null,
  };
  render();
  void runDiff();
}

function invalidateModalPreview(): void {
  if (!modal) return;
  if (modal.previewKey !== null || modal.previewResult !== null) {
    modal.previewKey = null;
    modal.previewResult = null;
    updateModalFooterOnly();
  }
}

function updateModalFooterOnly(): void {
  const execBtn = document.getElementById("modal-exec-btn") as HTMLButtonElement | null;
  if (execBtn && modal) {
    const canExec = Boolean(
      !modal.loading &&
        modal.phase === "form" &&
        modal.previewResult?.ok &&
        modal.previewKey === computeFormKey(modal)
    );
    execBtn.disabled = !canExec;
  }
  const staleNote = document.getElementById("modal-stale-note");
  if (staleNote && modal) {
    staleNote.textContent = "Inputs changed — re-run Dry-Run Preview before executing.";
  }
}

// --- Renderers ---

function renderHeader(): HTMLElement {
  const repoPath = state?.git_root || lastCwd || "";
  const repoName = basenameOf(repoPath);
  const dirtyCount = state?.host_git?.dirtyCount ?? null;
  const hostOk = state?.host_git?.ok ?? false;
  const hostSample = state?.host_git?.sample ?? [];

  let hostPill: HTMLElement;
  if (!state || !state.ok) {
    hostPill = h("span", { className: "pill pill-muted" }, "HOST —");
  } else if (dirtyCount === 0 && hostOk) {
    hostPill = h(
      "span",
      { className: "pill pill-ok", title: "Host git working tree is clean" },
      h("span", { className: "dot" }),
      "CLEAN"
    );
  } else if (typeof dirtyCount === "number" && dirtyCount > 0) {
    const sampleTitle = hostSample.length > 0 ? `Dirty files:\n${hostSample.join("\n")}` : `${dirtyCount} dirty files`;
    hostPill = h(
      "span",
      { className: "pill pill-warn", title: sampleTitle },
      h("span", { className: "dot" }),
      `${dirtyCount} DIRTY`
    );
  } else {
    hostPill = h("span", { className: "pill pill-muted", title: "Host git status unavailable" }, "GIT ?");
  }

  const maxJobs = state?.leases?.global_max_jobs ?? 0;
  const usedJobs = state?.leases?.used_pooled_jobs ?? 0;
  const pct = maxJobs > 0 ? Math.min(100, Math.round((usedJobs / maxJobs) * 100)) : 0;
  const gaugeFillCls = pct >= 90 ? "gauge-fill err" : pct >= 70 ? "gauge-fill warn" : "gauge-fill";
  const gaugeEl = h(
    "div",
    {
      className: "lease-gauge",
      title: `Pooled build-slot jobs: ${usedJobs} used / ${maxJobs} global max`,
    },
    h("div", { className: "gauge-track" }, h("div", { className: gaugeFillCls, style: `width:${pct}%` })),
    h("span", { className: "mono" }, maxJobs > 0 ? `${usedJobs}/${maxJobs}` : "0/—"),
    h("span", { className: "muted" }, "LEASES")
  );

  const blocking = getBlockingOps();
  const hasDoctor = blocking.some((o) => o.status === "needs_doctor");
  const blockingCls =
    blocking.length === 0 ? "pill pill-btn pill-muted" : hasDoctor ? "pill pill-btn pill-err" : "pill pill-btn pill-warn";
  const blockingPill = h(
    "button",
    {
      type: "button",
      className: blockingCls,
      title: blocking.length > 0 ? "Click to inspect blocking ops" : "No blocking ops",
    },
    blocking.length > 0 ? h("span", { className: "dot" }) : null,
    blocking.length > 0 ? `${blocking.length} BLOCKING` : "0 BLOCK"
  );
  blockingPill.addEventListener("click", () => {
    activeTab = "leases";
    render();
  });

  const refreshBtn = h(
    "button",
    { type: "button", className: "btn btn-xs", disabled: loadingState, title: "Refresh studio state" },
    svgIcon(["M13.5 8a5.5 5.5 0 1 1-1.6-3.9", "M13.5 2.5v3h-3"], loadingState ? "spin" : ""),
    "Refresh"
  );
  refreshBtn.addEventListener("click", () => void refreshState({ includeDeleted: deletedLoaded }));

  const gcBtn = h(
    "button",
    {
      type: "button",
      className: "btn btn-xs",
      disabled: !state?.ok,
      title: "Run garbage collection (--dry-run preview first)",
    },
    "GC"
  );
  gcBtn.addEventListener("click", () => openActionModal("gc"));

  const doctorBtn = h(
    "button",
    {
      type: "button",
      className: blocking.length > 0 ? "btn btn-xs btn-danger" : "btn btn-xs",
      disabled: !state?.ok,
      title: "Run MetaFS doctor (--dry-run preview first)",
    },
    "Doctor"
  );
  doctorBtn.addEventListener("click", () => openActionModal("doctor", { repair: hasDoctor }));

  return h(
    "header",
    { className: "header-bar" },
    h(
      "div",
      { className: "brand-group", title: repoPath || "MetaFS Studio" },
      brandLogo(),
      h(
        "div",
        { className: "repo-title-wrap" },
        h("div", { className: "repo-name" }, repoName),
        h("div", { className: "repo-subtitle" }, "MetaFS Studio")
      )
    ),
    h("div", { className: "telemetry-strip" }, hostPill, gaugeEl, blockingPill),
    h("div", { className: "header-actions" }, refreshBtn, gcBtn, doctorBtn)
  );
}

function renderTabs(): HTMLElement {
  const wsCount = state?.workspaces?.length ?? 0;
  const pinCount = extractPins().length;
  const opsCount = extractOps().length;
  const blockingCount = getBlockingOps().length;
  const delCount = state?.deleted?.length ?? 0;

  const tabs: Array<{ id: TabId; label: string; count?: number | string; alert?: boolean }> = [
    { id: "workspaces", label: "Workspaces", count: wsCount },
    { id: "pins", label: "Pins & Refs", count: pinCount },
    { id: "leases", label: "Leases & Ops", count: blockingCount > 0 ? `${blockingCount}!` : opsCount, alert: blockingCount > 0 },
    { id: "deleted", label: "Deleted Audit", count: deletedLoaded ? delCount : "…" },
  ];

  const bar = h("nav", { className: "tabs-bar", role: "tablist", "aria-label": "Studio sections" });
  for (const t of tabs) {
    const selected = activeTab === t.id;
    const btn = h(
      "button",
      {
        type: "button",
        role: "tab",
        className: "tab-btn",
        "aria-selected": selected ? "true" : "false",
      },
      t.label,
      t.count !== undefined
        ? h("span", { className: t.alert ? "tab-count alert" : "tab-count" }, String(t.count))
        : null
    );
    btn.addEventListener("click", () => {
      activeTab = t.id;
      if (t.id === "deleted" && !deletedLoaded && !deletedLoading && state?.ok) {
        void refreshState({ includeDeleted: true });
        return;
      }
      render();
    });
    bar.appendChild(btn);
  }
  return bar;
}

function renderDiagnostic(): HTMLElement {
  const errCode = state?.error || "UNINITIALIZED";
  const errMsg =
    state?.message ||
    (state?.initialized === false
      ? "MetaFS is not initialized in this repository."
      : "Waiting for MetaFS state from MCP server.");

  const retryBtn = h("button", { type: "button", className: "btn btn-primary btn-xs" }, "Retry");
  retryBtn.addEventListener("click", () => void refreshState());

  return h(
    "div",
    { className: "diag-card" },
    h(
      "div",
      { className: "row-between" },
      h("span", { className: "pill pill-err mono" }, errCode),
      retryBtn
    ),
    h("div", null, errMsg),
    state?.git_root ? h("div", { className: "mono muted" }, `repo: ${state.git_root}`) : null,
    state?.metafs_bin ? h("div", { className: "mono muted" }, `bin: ${state.metafs_bin}`) : null,
    h(
      "div",
      { className: "muted" },
      "To initialize MetaFS in a Git repository, run ",
      h("span", { className: "code-inline" }, "metafs init"),
      " and reopen Studio."
    )
  );
}

function renderWorkspaceCard(ws: Workspace): HTMLElement {
  const stateCls =
    ws.state === "ready"
      ? "pill pill-ok"
      : ws.state === "error" || ws.state === "corrupt"
        ? "pill pill-err"
        : "pill pill-info";

  const portRange =
    typeof ws.port_base === "number" && typeof ws.port_stride === "number"
      ? `${ws.port_base}..${ws.port_base + ws.port_stride - 1}`
      : "none";

  const slotText =
    ws.slot !== null && ws.slot !== undefined
      ? `slot ${ws.slot}${ws.namespace ? ` · ${ws.namespace}` : ""}`
      : "unassigned";

  const portEntries = ws.ports && typeof ws.ports === "object" ? Object.entries(ws.ports) : [];
  const dirEntries = ws.dirs && typeof ws.dirs === "object" ? Object.entries(ws.dirs) : [];
  const dirsTip = dirEntries.length > 0 ? dirEntries.map(([k, v]) => `${k}: ${String(v)}`).join("\n") : ws.work_path;

  const diffBtn = h("button", { type: "button", className: "btn btn-xs btn-accent-soft" }, "Diff");
  diffBtn.addEventListener("click", () => openDiffDrawer(ws.name));

  const snapBtn = h("button", { type: "button", className: "btn btn-xs" }, "Snap");
  snapBtn.addEventListener("click", () => openActionModal("snap", { ws: ws.name }));

  const restoreBtn = h("button", { type: "button", className: "btn btn-xs" }, "Restore");
  restoreBtn.addEventListener("click", () =>
    openActionModal("restore", {
      ws: ws.name,
      target: ws.next_seq && ws.next_seq > 1 ? `${ws.name}@ckpt-${ws.next_seq - 1}` : `${ws.name}@base`,
    })
  );

  const exportBtn = h("button", { type: "button", className: "btn btn-xs" }, "Export");
  exportBtn.addEventListener("click", () =>
    openActionModal("export", { ws: ws.name, branch: `metafs/${ws.name}` })
  );

  const pinBtn = h("button", { type: "button", className: "btn btn-xs" }, "Pin");
  pinBtn.addEventListener("click", () =>
    openActionModal("pin", { ws: ws.name, target: `${ws.name}@cursor`, pin_name: `${ws.name}-ckpt` })
  );

  const rmBtn = h("button", { type: "button", className: "btn btn-xs btn-danger" }, "Rm");
  rmBtn.addEventListener("click", () => openActionModal("rm", { ws: ws.name }));

  const attachBtn = canAttachContext
    ? h(
        "button",
        { type: "button", className: "btn btn-xs", title: "Attach workspace context to next message" },
        "Attach"
      )
    : null;
  if (attachBtn) {
    attachBtn.addEventListener("click", () => void attachWorkspaceContext(ws));
  }

  return h(
    "article",
    { className: ws.unexported_changes ? "ws-card has-unexported" : "ws-card" },
    h(
      "div",
      { className: "ws-card-head" },
      h(
        "div",
        { className: "ws-id-block" },
        h("div", { className: "ws-name-row" }, h("span", { className: "ws-name", title: ws.work_path }, ws.name)),
        h("span", { className: "ws-node-id", title: `${ws.node_id}\n${dirsTip}` }, shortId(ws.node_id, 10, 4))
      ),
      h(
        "div",
        { className: "ws-badges" },
        ws.unexported_changes ? h("span", { className: "pill pill-warn" }, "UNEXPORTED") : null,
        h("span", { className: stateCls }, ws.state || "unknown")
      )
    ),
    h(
      "div",
      { className: "ws-meta-grid" },
      h("div", { className: "meta-cell" }, h("span", { className: "meta-label" }, "Slot / NS"), h("span", { className: "meta-value", title: slotText }, slotText)),
      h("div", { className: "meta-cell" }, h("span", { className: "meta-label" }, "Port Range"), h("span", { className: "meta-value" }, portRange)),
      h("div", { className: "meta-cell" }, h("span", { className: "meta-label" }, "Next Seq"), h("span", { className: "meta-value" }, `#${ws.next_seq ?? "—"}`)),
      h(
        "div",
        { className: "meta-cell" },
        h("span", { className: "meta-label" }, "Base → Cursor"),
        h(
          "span",
          {
            className: "meta-value",
            title: `base: ${ws.base_commit_sha || "—"}\ncursor: ${ws.cursor_commit_sha || "—"}`,
          },
          `${shortSha(ws.base_commit_sha)} → ${shortSha(ws.cursor_commit_sha)}`
        )
      )
    ),
    portEntries.length > 0
      ? h(
          "div",
          { className: "ports-row" },
          ...portEntries.map(([k, v]) => h("span", { className: "port-chip" }, `${k}=${formatPortValue(v)}`))
        )
      : null,
    h("div", { className: "ws-actions" }, diffBtn, snapBtn, restoreBtn, exportBtn, pinBtn, rmBtn, attachBtn)
  );
}

function renderWorkspacesTab(): HTMLElement {
  const wss = state?.workspaces ?? [];
  if (wss.length === 0) {
    return h(
      "div",
      { className: "empty-box" },
      h("div", { className: "empty-title" }, "No live MetaFS workspaces"),
      h(
        "div",
        { className: "empty-desc" },
        "Spawn an isolated CoW workspace using ",
        h("span", { className: "code-inline" }, "metafs_prepare_worker"),
        " or run ",
        h("span", { className: "code-inline" }, "metafs create <name> --from host"),
        " to replace cold git worktrees."
      )
    );
  }
  return h("div", { className: "ws-grid" }, ...wss.map(renderWorkspaceCard));
}

function renderPinsTab(): HTMLElement {
  const pins = extractPins();
  const rawRefs = extractRawRefs();

  const newPinBtn = h("button", { type: "button", className: "btn btn-xs btn-primary" }, "New Pin");
  newPinBtn.addEventListener("click", () => {
    const firstWs = state?.workspaces?.[0]?.name || "";
    openActionModal("pin", { target: firstWs ? `${firstWs}@cursor` : "", pin_name: "" });
  });

  const pinsSection = h(
    "section",
    { className: "section-card" },
    h("div", { className: "section-head" }, h("span", { className: "section-title" }, `Pins (${pins.length})`), newPinBtn),
    pins.length === 0
      ? h("div", { className: "section-body muted" }, "No user pins anchored yet.")
      : h(
          "div",
          { className: "table-scroll" },
          h(
            "table",
            { className: "data-table" },
            h("thead", null, h("tr", null, h("th", null, "Pin"), h("th", null, "SHA"), h("th", null, "Ref"), h("th", null, "Action"))),
            h(
              "tbody",
              null,
              ...pins.map((p) => {
                const pinName = p.pin_name || p.name || "";
                const unpinBtn = h("button", { type: "button", className: "btn btn-xs btn-danger" }, "Unpin");
                unpinBtn.addEventListener("click", () => openActionModal("unpin", { pin_name: pinName }));
                return h(
                  "tr",
                  null,
                  h("td", { className: "mono" }, pinName || "—"),
                  h("td", { className: "mono", title: p.sha || "" }, shortSha(p.sha)),
                  h("td", { className: "mono cell-trunc muted", title: p.ref || "" }, p.ref || "—"),
                  h("td", null, unpinBtn)
                );
              })
            )
          )
        )
  );

  const kindCounts = new Map<string, number>();
  for (const r of rawRefs) {
    const k = r.kind || "other";
    kindCounts.set(k, (kindCounts.get(k) ?? 0) + 1);
  }

  const toggleBtn = h("button", { type: "button", className: "btn btn-xs" }, refsExpanded ? "Collapse" : "Expand");
  toggleBtn.addEventListener("click", () => {
    refsExpanded = !refsExpanded;
    render();
  });

  const refsSection = h(
    "section",
    { className: "section-card" },
    h(
      "div",
      { className: "section-head" },
      h("span", { className: "section-title" }, `Hidden refs/metafs/* (${rawRefs.length})`),
      toggleBtn
    ),
    h(
      "div",
      { className: "section-body" },
      kindCounts.size > 0
        ? h(
            "div",
            { className: "chip-row" },
            ...Array.from(kindCounts.entries()).map(([k, cnt]) => h("span", { className: "pill mono" }, `${k}: ${cnt}`))
          )
        : h("div", { className: "muted" }, "No hidden refs/metafs/* entries returned."),
      refsExpanded && rawRefs.length > 0
        ? h(
            "div",
            { className: "table-scroll" },
            h(
              "table",
              { className: "data-table" },
              h(
                "thead",
                null,
                h("tr", null, h("th", null, "Ref"), h("th", null, "Kind"), h("th", null, "Node"), h("th", null, "Seq"), h("th", null, "SHA"))
              ),
              h(
                "tbody",
                null,
                ...rawRefs.map((r) =>
                  h(
                    "tr",
                    null,
                    h(
                      "td",
                      { className: "mono cell-trunc", title: r.ref || "" },
                      r.ref || "—",
                      r.transient ? " " : null,
                      r.transient ? h("span", { className: "pill pill-warn" }, "transient") : null
                    ),
                    h("td", { className: "mono" }, r.kind || "—"),
                    h("td", { className: "mono", title: r.node_id || "" }, r.node_id ? shortId(r.node_id, 7, 4) : "—"),
                    h("td", { className: "mono" }, r.seq !== null && r.seq !== undefined ? `#${r.seq}` : "—"),
                    h("td", { className: "mono", title: r.sha || "" }, shortSha(r.sha))
                  )
                )
              )
            )
          )
        : null
    )
  );

  return h("div", { style: "display:flex;flex-direction:column;gap:12px" }, pinsSection, refsSection);
}

function renderLeasesTab(): HTMLElement {
  const maxJobs = state?.leases?.global_max_jobs ?? 0;
  const usedJobs = state?.leases?.used_pooled_jobs ?? 0;
  const leases = state?.leases?.leases ?? [];
  const resourceLocks = state?.leases?.resource_locks ?? [];
  const ops = extractOps();
  const blocking = getBlockingOps();

  const leasesSection = h(
    "section",
    { className: "section-card" },
    h(
      "div",
      { className: "section-head" },
      h("span", { className: "section-title" }, `Active Build-Slot Leases (${leases.length})`),
      h("span", { className: "pill mono" }, `POOL ${usedJobs} / ${maxJobs || "—"}`)
    ),
    leases.length === 0
      ? h("div", { className: "section-body muted" }, "No active or zombie build-slot leases.")
      : h(
          "div",
          { className: "table-scroll" },
          h(
            "table",
            { className: "data-table" },
            h(
              "thead",
              null,
              h(
                "tr",
                null,
                h("th", null, "Slot"),
                h("th", null, "Workspace / Owner"),
                h("th", null, "PID / PGID"),
                h("th", null, "Jobs"),
                h("th", null, "Mode"),
                h("th", null, "Status"),
                h("th", null, "Acquired"),
                h("th", null, "Ledger")
              )
            ),
            h(
              "tbody",
              null,
              ...leases.map((l) => {
                const dead = l.alive_status && l.alive_status !== "alive";
                const ownerLabel = l.workspace_name || (l.owner_token ? shortId(l.owner_token, 7, 4) : (l.node_id ? shortId(l.node_id, 7, 4) : "—"));
                return h(
                  "tr",
                  { className: dead ? "row-warn" : "" },
                  h("td", { className: "mono" }, String(l.slot_id ?? "—")),
                  h("td", { className: "mono", title: l.owner_token || l.workspace_name || l.node_id || "" }, ownerLabel),
                  h("td", { className: "mono" }, `${l.holder_pid ?? "?"} / ${l.holder_pgid ?? "?"}`),
                  h("td", { className: "mono" }, String(l.jobs_granted ?? 0)),
                  h("td", { className: "mono" }, l.lease_mode || "—"),
                  h(
                    "td",
                    null,
                    h("span", { className: dead ? "pill pill-warn" : "pill pill-ok" }, l.alive_status || "unknown")
                  ),
                  h("td", { className: "mono" }, formatTime(l.acquired_at_ms)),
                  h("td", { className: "mono cell-trunc", title: l.ledger || "" }, l.ledger || "—")
                );
              })
            )
          )
        )
  );

  const runDocBtn = h("button", { type: "button", className: "btn btn-xs btn-danger" }, "Run Doctor");
  runDocBtn.addEventListener("click", () => openActionModal("doctor", { repair: true }));

  const opsSection = h(
    "section",
    { className: "section-card" },
    h(
      "div",
      { className: "section-head" },
      h(
        "span",
        { className: "section-title" },
        `Operation Journal (${ops.length})`,
        blocking.length > 0 ? h("span", { className: "pill pill-err" }, `${blocking.length} BLOCKING`) : null
      ),
      blocking.length > 0 ? runDocBtn : null
    ),
    ops.length === 0
      ? h("div", { className: "section-body muted" }, "No operations recorded.")
      : h(
          "div",
          { className: "table-scroll" },
          h(
            "table",
            { className: "data-table" },
            h(
              "thead",
              null,
              h(
                "tr",
                null,
                h("th", null, "Op ID"),
                h("th", null, "Type"),
                h("th", null, "Node"),
                h("th", null, "Step"),
                h("th", null, "Status"),
                h("th", null, "PID"),
                h("th", null, "Updated"),
                h("th", null, "Error")
              )
            ),
            h(
              "tbody",
              null,
              ...ops.map((op) => {
                const isErr = op.status === "needs_doctor";
                const isWarn = op.status === "pending" || op.status === "in_progress";
                const statusCls = isErr
                  ? "pill pill-err"
                  : isWarn
                    ? "pill pill-warn"
                    : op.status === "committed"
                      ? "pill pill-ok"
                      : "pill pill-muted";
                return h(
                  "tr",
                  { className: isErr ? "row-err" : isWarn ? "row-warn" : "" },
                  h("td", { className: "mono", title: op.op_id || "" }, shortId(op.op_id, 8, 4)),
                  h("td", { className: "mono" }, op.op_type || "—"),
                  h("td", { className: "mono", title: op.node_id || "" }, op.node_id ? shortId(op.node_id, 7, 4) : "—"),
                  h("td", { className: "mono" }, op.step || "—"),
                  h("td", null, h("span", { className: statusCls }, op.status || "—")),
                  h("td", { className: "mono" }, op.pid ? `${op.pid} (${op.alive_status || "?"})` : "—"),
                  h("td", { className: "mono" }, formatTime(op.updated_at_ms)),
                  h("td", { className: "mono cell-trunc", title: op.error_message || "" }, op.error_message || "—")
                );
              })
            )
          )
        )
  );

  const resourceLocksSection = h(
    "section",
    { className: "section-card" },
    h(
      "div",
      { className: "section-head" },
      h("span", { className: "section-title" }, `Active Dynamic Resource Locks (${resourceLocks.length})`)
    ),
    resourceLocks.length === 0
      ? h("div", { className: "section-body muted" }, "No active or zombie dynamic resource locks.")
      : h(
          "div",
          { className: "table-scroll" },
          h(
            "table",
            { className: "data-table" },
            h(
              "thead",
              null,
              h(
                "tr",
                null,
                h("th", null, "Lock"),
                h("th", null, "Resource"),
                h("th", null, "Count/Cap"),
                h("th", null, "Workspace / Owner"),
                h("th", null, "PID / PGID"),
                h("th", null, "Status"),
                h("th", null, "Ledger")
              )
            ),
            h(
              "tbody",
              null,
              ...resourceLocks.map((lr) => {
                const dead = lr.alive_status && lr.alive_status !== "alive";
                return h(
                  "tr",
                  { className: dead ? "row-warn" : "" },
                  h("td", { className: "mono" }, `lock:${lr.lock_id ?? "—"}`),
                  h("td", { className: "mono" }, lr.resource_name || "—"),
                  h("td", { className: "mono" }, `${lr.count_granted ?? 0}/${lr.capacity_hint ?? 0}`),
                  h("td", { className: "mono cell-trunc", title: lr.owner_token || "" }, lr.workspace_name || lr.owner_token || "external"),
                  h("td", { className: "mono" }, `${lr.holder_pid ?? "?"} / ${lr.holder_pgid ?? "?"}`),
                  h(
                    "td",
                    null,
                    h("span", { className: dead ? "pill pill-warn" : "pill pill-ok" }, lr.alive_status || "unknown")
                  ),
                  h("td", { className: "mono" }, lr.ledger || "—")
                );
              })
            )
          )
        )
  );

  return h("div", { style: "display:flex;flex-direction:column;gap:12px" }, leasesSection, resourceLocksSection, opsSection);
}

function renderDeletedTab(): HTMLElement {
  const rows = state?.deleted ?? [];

  const reloadBtn = h(
    "button",
    { type: "button", className: "btn btn-xs", disabled: deletedLoading },
    deletedLoading ? "Loading…" : "Reload Audit"
  );
  reloadBtn.addEventListener("click", () => void refreshState({ includeDeleted: true }));

  return h(
    "section",
    { className: "section-card" },
    h(
      "div",
      { className: "section-head" },
      h("span", { className: "section-title" }, `Immutable Deleted Workspace Audit (${deletedLoaded ? rows.length : "—"})`),
      reloadBtn
    ),
    deletedLoading && !deletedLoaded
      ? h("div", { className: "section-body muted" }, "Fetching deleted workspace audit rows…")
      : !deletedLoaded
        ? h("div", { className: "section-body muted" }, "Click Reload Audit to fetch deleted workspaces.")
        : rows.length === 0
          ? h("div", { className: "section-body muted" }, "No deleted workspace audit records.")
          : h(
              "div",
              { className: "table-scroll" },
              h(
                "table",
                { className: "data-table" },
                h(
                  "thead",
                  null,
                  h(
                    "tr",
                    null,
                    h("th", null, "Name"),
                    h("th", null, "Node ID"),
                    h("th", null, "Origin"),
                    h("th", null, "Last Export"),
                    h("th", null, "Flags"),
                    h("th", null, "Deleted At"),
                    h("th", null, "Op ID")
                  )
                ),
                h(
                  "tbody",
                  null,
                  ...rows.map((d) =>
                    h(
                      "tr",
                      null,
                      h("td", { className: "mono" }, d.name || "—"),
                      h("td", { className: "mono", title: d.node_id || "" }, shortId(d.node_id, 10, 4)),
                      h(
                        "td",
                        { className: "mono" },
                        d.origin_kind || "—",
                        d.origin_source_name ? ` (${d.origin_source_name})` : ""
                      ),
                      h(
                        "td",
                        { className: "mono cell-trunc", title: `${d.last_export_ref || ""}\n${d.last_export_sha || ""}` },
                        d.last_export_ref ? `${d.last_export_ref} (${shortSha(d.last_export_sha)})` : "none"
                      ),
                      h(
                        "td",
                        null,
                        d.discarded_unexported ? h("span", { className: "pill pill-warn" }, "discarded") : null,
                        d.discarded_unexported ? " " : null,
                        d.born_dirty ? h("span", { className: "pill pill-warn" }, "born_dirty") : null,
                        d.born_dirty ? " " : null,
                        d.slot_released ? h("span", { className: "pill pill-muted" }, "slot_released") : null,
                        !d.discarded_unexported && !d.born_dirty && !d.slot_released ? "—" : null
                      ),
                      h("td", { className: "mono" }, formatTime(d.deleted_at_ms)),
                      h("td", { className: "mono", title: d.deleted_by_op_id || "" }, shortId(d.deleted_by_op_id, 8, 4))
                    )
                  )
                )
              )
            )
  );
}

function buildRefSuggestions(): string[] {
  const opts = new Set<string>(["host"]);
  for (const ws of state?.workspaces ?? []) {
    opts.add(ws.name);
    opts.add(`${ws.name}@base`);
    opts.add(`${ws.name}@cursor`);
    opts.add(`${ws.name}@tip`);
    if (typeof ws.next_seq === "number" && ws.next_seq > 1) {
      opts.add(`${ws.name}@ckpt-${ws.next_seq - 1}`);
    }
  }
  for (const p of extractPins()) {
    const nm = p.pin_name || p.name;
    if (nm) opts.add(`pin:${nm}`);
    if (p.ref) opts.add(p.ref);
  }
  return Array.from(opts);
}

function renderDiffDrawer(): HTMLElement | null {
  if (!diffDrawer.open) return null;

  const suggestions = buildRefSuggestions();
  const dlId = "studio-diff-targets";
  const datalist = h("datalist", { id: dlId }, ...suggestions.map((s) => h("option", { value: s })));

  const fromInput = h("input", {
    type: "text",
    className: "diff-input",
    list: dlId,
    value: diffDrawer.from,
    placeholder: "from (e.g. ws@base)",
    "aria-label": "Diff source ref",
  }) as HTMLInputElement;
  fromInput.addEventListener("input", () => {
    diffDrawer.from = fromInput.value;
  });
  fromInput.addEventListener("keydown", (e) => {
    if (e.key === "Enter") void runDiff();
  });

  const toInput = h("input", {
    type: "text",
    className: "diff-input",
    list: dlId,
    value: diffDrawer.to,
    placeholder: "to (e.g. ws)",
    "aria-label": "Diff target ref",
  }) as HTMLInputElement;
  toInput.addEventListener("input", () => {
    diffDrawer.to = toInput.value;
  });
  toInput.addEventListener("keydown", (e) => {
    if (e.key === "Enter") void runDiff();
  });

  const statCheck = h("input", { type: "checkbox", checked: diffDrawer.statOnly }) as HTMLInputElement;
  statCheck.addEventListener("change", () => {
    diffDrawer.statOnly = statCheck.checked;
    void runDiff();
  });

  const loadBtn = h("button", { type: "button", className: "btn btn-xs btn-primary", disabled: diffDrawer.loading }, diffDrawer.loading ? "Loading…" : "Load");
  loadBtn.addEventListener("click", () => void runDiff());

  const attachBtn =
    canAttachContext && diffDrawer.result?.ok
      ? h("button", { type: "button", className: "btn btn-xs" }, "Attach")
      : null;
  if (attachBtn && diffDrawer.result) {
    const res = diffDrawer.result;
    attachBtn.addEventListener("click", () => void attachDiffContext(res));
  }

  const closeBtn = h("button", { type: "button", className: "btn btn-xs btn-icon", "aria-label": "Close diff drawer" }, "×");
  closeBtn.addEventListener("click", () => {
    diffDrawer.open = false;
    render();
  });

  let bodyContent: HTMLElement;
  if (diffDrawer.loading) {
    bodyContent = h("div", { className: "section-body muted mono" }, `Running metafs diff ${diffDrawer.from}..${diffDrawer.to}…`);
  } else if (!diffDrawer.result) {
    bodyContent = h("div", { className: "section-body muted" }, "Select endpoints and click Load.");
  } else if (!diffDrawer.result.ok) {
    bodyContent = h("div", { className: "section-body" }, h("div", { className: "banner banner-err mono" }, diffDrawer.result.error || "Diff failed"));
  } else if (!diffDrawer.result.patch || diffDrawer.result.patch.length === 0) {
    const emptyMsg =
      diffDrawer.result.files_changed && diffDrawer.result.files_changed > 0
        ? `Summary shown above (${diffDrawer.result.files_changed} file${diffDrawer.result.files_changed === 1 ? "" : "s"} changed; empty patch body).`
        : "No differences between selected endpoints.";
    bodyContent = h("div", { className: "section-body muted" }, emptyMsg);
  } else {
    const lines = diffDrawer.result.patch.split(/\r?\n/);
    bodyContent = h(
      "div",
      { className: "diff-body" },
      ...lines.map((line) => {
        let cls = "diff-line diff-line-ctx";
        if (line.startsWith("diff ") || line.startsWith("index ") || line.startsWith("--- ") || line.startsWith("+++ ") || line.startsWith("new file ") || line.startsWith("deleted file ")) {
          cls = "diff-line diff-line-meta";
        } else if (line.startsWith("@@")) {
          cls = "diff-line diff-line-hunk";
        } else if (line.startsWith("+")) {
          cls = "diff-line diff-line-add";
        } else if (line.startsWith("-")) {
          cls = "diff-line diff-line-del";
        }
        return h("div", { className: cls }, line.length === 0 ? " " : line);
      })
    );
  }

  const backdrop = h(
    "div",
    { className: "drawer-backdrop", role: "dialog", "aria-modal": "true", "aria-label": "Live Diff Viewer" },
    h(
      "div",
      { className: "drawer-panel" },
      h(
        "div",
        { className: "drawer-head" },
        h(
          "div",
          { className: "drawer-title" },
          "Live Diff Viewer",
          diffDrawer.result?.quadrant ? h("span", { className: "pill pill-info mono" }, diffDrawer.result.quadrant) : null
        ),
        h("div", { style: "display:flex;gap:6px;align-items:center" }, attachBtn, closeBtn)
      ),
      h(
        "div",
        { className: "diff-controls" },
        datalist,
        fromInput,
        h("span", { className: "mono muted" }, ".."),
        toInput,
        h("label", { className: "check-row", style: "align-items:center;white-space:nowrap" }, statCheck, h("span", { className: "mono" }, "--stat")),
        loadBtn
      ),
      diffDrawer.result?.ok
        ? h(
            "div",
            { className: "diff-meta-bar" },
            h("span", { className: "mono muted" }, `${diffDrawer.result.files_changed ?? 0} files`),
            h("span", { className: "diff-stat-add" }, `+${diffDrawer.result.additions ?? 0}`),
            h("span", { className: "diff-stat-del" }, `-${diffDrawer.result.deletions ?? 0}`),
            diffDrawer.result.truncated
              ? h("span", { className: "pill pill-warn" }, "TRUNCATED AT 256 KiB")
              : null
          )
        : null,
      bodyContent
    )
  );
  backdrop.addEventListener("click", (e) => {
    if (e.target === backdrop) {
      diffDrawer.open = false;
      render();
    }
  });
  return backdrop;
}

function renderEffectsBlock(res: ActionResult, isDryRun: boolean): HTMLElement {
  const eff = res.effects || {};
  const snaps = eff.snapshots_created ?? [];
  const refsWritten = eff.refs_written ?? [];
  const refsDeleted = eff.refs_deleted ?? [];
  const wsMutated = eff.workspaces_mutated ?? [];
  const facets = eff.facets_touched ?? [];
  const runtimePaths = eff.runtime_paths ?? [];
  const degradations = eff.degradations ?? [];
  const warnings = res.warnings ?? [];
  const errText = extractErrorText(res.error);

  const hasAny =
    snaps.length > 0 ||
    refsWritten.length > 0 ||
    refsDeleted.length > 0 ||
    wsMutated.length > 0 ||
    facets.length > 0 ||
    runtimePaths.length > 0 ||
    degradations.length > 0;

  const badgeText = !res.ok
    ? isDryRun
      ? "DRY-RUN BLOCKED"
      : "EXECUTION FAILED"
    : isDryRun
      ? "DRY-RUN PREVIEW OK"
      : "COMMITTED";

  return h(
    "div",
    { className: "effects-box" },
    h(
      "div",
      { className: "effects-head" },
      h("span", { className: res.ok ? "pill pill-ok" : "pill pill-err" }, badgeText),
      res.op_id ? h("span", { className: "mono muted", title: res.op_id }, `op: ${shortId(res.op_id, 10, 4)}`) : null
    ),
    res.command ? h("div", { className: "effects-cmd", title: res.command }, res.command) : null,
    h(
      "div",
      { className: "effects-list" },
      errText ? h("div", { className: "effect-item err" }, errText) : null,
      snaps.length > 0
        ? h(
            "div",
            null,
            h("div", { className: "effect-group-title" }, `Snapshots Created (${snaps.length})`),
            ...snaps.map((s) =>
              h(
                "div",
                { className: "effect-item" },
                `${s.kind || "snap"} #${s.seq ?? "?"} · ${shortSha(s.sha)} (${shortId(s.node_id, 7, 4)})${s.reason ? ` — ${s.reason}` : ""}`
              )
            )
          )
        : null,
      refsWritten.length > 0
        ? h(
            "div",
            null,
            h("div", { className: "effect-group-title" }, `Refs Written (${refsWritten.length})`),
            ...refsWritten.map((r) =>
              h("div", { className: "effect-item" }, `${r.ref || "?"}: ${shortSha(r.old_sha)} → ${shortSha(r.new_sha)}`)
            )
          )
        : null,
      refsDeleted.length > 0
        ? h(
            "div",
            null,
            h("div", { className: "effect-group-title" }, `Refs Deleted (${refsDeleted.length})`),
            ...refsDeleted.map((r) =>
              h("div", { className: "effect-item warn" }, `DELETE ${r.ref || "?"} (was ${shortSha(r.old_sha)})`)
            )
          )
        : null,
      wsMutated.length > 0
        ? h(
            "div",
            null,
            h("div", { className: "effect-group-title" }, `Workspaces Mutated (${wsMutated.length})`),
            ...wsMutated.map((w) =>
              h("div", { className: "effect-item" }, `${w.name || shortId(w.node_id, 8, 4)} → ${w.action || "mutated"}`)
            )
          )
        : null,
      facets.length > 0
        ? h(
            "div",
            null,
            h("div", { className: "effect-group-title" }, "Facets Touched"),
            h("div", { className: "ports-row" }, ...facets.map((f) => h("span", { className: "port-chip" }, f)))
          )
        : null,
      runtimePaths.length > 0
        ? h(
            "div",
            null,
            h("div", { className: "effect-group-title" }, `Runtime Paths (${runtimePaths.length})`),
            ...runtimePaths.map((p) => h("div", { className: "effect-item" }, p))
          )
        : null,
      degradations.length > 0
        ? h(
            "div",
            null,
            h("div", { className: "effect-group-title" }, `Degradations (${degradations.length})`),
            ...degradations.map((d) => h("div", { className: "effect-item warn" }, `${d.code || "WARN"}: ${d.message || ""}`))
          )
        : null,
      warnings.length > 0
        ? h(
            "div",
            null,
            h("div", { className: "effect-group-title" }, `Warnings (${warnings.length})`),
            ...warnings.map((w) => h("div", { className: "effect-item warn" }, formatWarning(w)))
          )
        : null,
      res.ok && !hasAny && warnings.length === 0
        ? h("div", { className: "muted" }, "No state mutations or warnings reported in effects.")
        : null
    )
  );
}

function renderActionModal(): HTMLElement | null {
  if (!modal) return null;
  const m = modal;
  const locked = m.loading || m.phase === "done";

  const form = h("div", { className: "form-grid" });

  const makeTextField = (
    label: string,
    val: string,
    onChange: (v: string) => void,
    opts: { placeholder?: string; readonly?: boolean; mono?: boolean; list?: string } = {}
  ) => {
    const input = h("input", {
      type: "text",
      className: opts.mono ? "input mono" : "input",
      value: val,
      placeholder: opts.placeholder,
      readonly: opts.readonly || locked,
      list: opts.list,
    }) as HTMLInputElement;
    input.addEventListener("input", () => {
      onChange(input.value);
      invalidateModalPreview();
    });
    return h("div", { className: "field" }, h("label", null, label), input);
  };

  const makeCheck = (
    label: string,
    hint: string,
    checked: boolean,
    onChange: (c: boolean) => void
  ) => {
    const cb = h("input", { type: "checkbox", checked, disabled: locked }) as HTMLInputElement;
    cb.addEventListener("change", () => {
      invalidateModalPreview();
      onChange(cb.checked);
    });
    return h(
      "label",
      { className: "check-row" },
      cb,
      h("span", null, h("strong", null, label), hint ? h("span", { className: "check-hint" }, hint) : null)
    );
  };

  const dlId = "studio-modal-targets";
  const datalist = h("datalist", { id: dlId }, ...buildRefSuggestions().map((s) => h("option", { value: s })));

  switch (m.action) {
    case "snap":
      form.appendChild(makeTextField("Workspace", m.ws, (v) => (m.ws = v), { readonly: true, mono: true }));
      form.appendChild(
        makeTextField("Message *", m.message, (v) => (m.message = v), { placeholder: "ckpt: describe snapshot" })
      );
      break;
    case "restore":
      form.appendChild(datalist);
      form.appendChild(makeTextField("Workspace", m.ws, (v) => (m.ws = v), { readonly: true, mono: true }));
      form.appendChild(
        makeTextField("Target", m.target, (v) => (m.target = v), { placeholder: "ws@base, ws@cursor, ws@tip, ws@ckpt-1, pin:name, or SHA", mono: true, list: dlId })
      );
      form.appendChild(
        makeCheck("--snap-first", "Create a safety snapshot of current changes before restoring.", m.snap_first, (c) => {
          m.snap_first = c;
          if (c) m.discard_changes = false;
          render();
        })
      );
      form.appendChild(
        makeCheck("--discard-changes", "Discard uncommitted edits in the workspace without snapping.", m.discard_changes, (c) => {
          m.discard_changes = c;
          if (c) m.snap_first = false;
          render();
        })
      );
      break;
    case "export": {
      form.appendChild(makeTextField("Workspace", m.ws, (v) => (m.ws = v), { readonly: true, mono: true }));
      form.appendChild(
        makeTextField("Branch", m.branch, (v) => (m.branch = v), { placeholder: "feat/my-branch", mono: true })
      );
      const ontoSel = h(
        "select",
        { className: "select mono", disabled: locked },
        h("option", { value: "head", selected: m.onto === "head" }, "head (current host HEAD)"),
        h("option", { value: "base", selected: m.onto === "base" }, "base (workspace origin base)")
      ) as HTMLSelectElement;
      ontoSel.value = m.onto;
      ontoSel.addEventListener("change", () => {
        m.onto = ontoSel.value === "base" ? "base" : "head";
        invalidateModalPreview();
      });
      form.appendChild(h("div", { className: "field" }, h("label", null, "Onto"), ontoSel));
      form.appendChild(
        makeTextField("Commit message *", m.message, (v) => (m.message = v), { placeholder: "export summary" })
      );
      form.appendChild(
        makeCheck("--overwrite-ref", "Overwrite existing target branch ref if it already exists.", m.overwrite_ref, (c) => {
          m.overwrite_ref = c;
        })
      );
      break;
    }
    case "pin":
      form.appendChild(datalist);
      form.appendChild(
        makeTextField("Target", m.target, (v) => (m.target = v), { placeholder: "ws@cursor, ws@tip, ws@ckpt-1, pin:name, or SHA", mono: true, list: dlId })
      );
      form.appendChild(
        makeTextField("Pin name", m.pin_name, (v) => (m.pin_name = v), { placeholder: "release-candidate-1", mono: true })
      );
      form.appendChild(
        makeCheck("--overwrite-ref", "Replace existing pin ref with the same name.", m.overwrite_ref, (c) => {
          m.overwrite_ref = c;
        })
      );
      break;
    case "unpin":
      form.appendChild(makeTextField("Pin name", m.pin_name, (v) => (m.pin_name = v), { readonly: true, mono: true }));
      break;
    case "rm":
      form.appendChild(makeTextField("Workspace", m.ws, (v) => (m.ws = v), { readonly: true, mono: true }));
      form.appendChild(
        makeCheck(
          "--discard-unexported",
          "Allow deletion even if workspace has unexported changes (irreversible; audit row preserved).",
          m.discard_unexported,
          (c) => {
            m.discard_unexported = c;
          }
        )
      );
      break;
    case "doctor":
      form.appendChild(
        makeCheck("--repair", "Repair pending / needs_doctor operations and clean stale locks.", m.repair, (c) => {
          m.repair = c;
        })
      );
      form.appendChild(
        makeCheck("--rebuild-cache", "Rebuild derived cache indexes.", m.rebuild_cache, (c) => {
          m.rebuild_cache = c;
        })
      );
      break;
    case "gc":
      form.appendChild(
        makeCheck("--purge-warm-cache", "Also purge warm build caches to reclaim maximum disk space.", m.purge_warm_cache, (c) => {
          m.purge_warm_cache = c;
        })
      );
      break;
  }

  const isDestructive = m.action === "rm" || (m.action === "restore" && m.discard_changes) || m.action === "unpin";
  const closeBtn = h("button", { type: "button", className: "btn btn-xs btn-icon", "aria-label": "Close modal" }, "×");
  closeBtn.addEventListener("click", () => {
    modal = null;
    render();
  });

  const footer = h("div", { className: "modal-foot" });
  if (m.phase === "done") {
    const doneBtn = h("button", { type: "button", className: "btn btn-primary" }, "Close");
    doneBtn.addEventListener("click", () => {
      modal = null;
      render();
    });
    footer.appendChild(doneBtn);
  } else {
    const cancelBtn = h("button", { type: "button", className: "btn", disabled: m.loading }, "Cancel");
    cancelBtn.addEventListener("click", () => {
      modal = null;
      render();
    });

    const previewBtn = h(
      "button",
      { type: "button", className: "btn btn-accent-soft", disabled: m.loading },
      m.phase === "previewing" ? "Previewing…" : "Preview Dry-Run"
    );
    previewBtn.addEventListener("click", () => void runModalDryRun());

    const canExec = Boolean(!m.loading && m.previewResult?.ok && m.previewKey === computeFormKey(m));
    const execBtn = h(
      "button",
      {
        id: "modal-exec-btn",
        type: "button",
        className: isDestructive ? "btn btn-danger-solid" : "btn btn-primary",
        disabled: !canExec,
      },
      m.phase === "executing" ? "Executing…" : "Confirm & Execute"
    );
    execBtn.addEventListener("click", () => void runModalExecute());

    footer.appendChild(cancelBtn);
    footer.appendChild(previewBtn);
    footer.appendChild(execBtn);
  }

  const backdrop = h(
    "div",
    { className: "modal-backdrop", role: "dialog", "aria-modal": "true", "aria-label": `MetaFS ${m.action}` },
    h(
      "div",
      { className: "modal-panel" },
      h(
        "div",
        { className: "modal-head" },
        h(
          "div",
          { className: "modal-title" },
          h("span", { className: isDestructive ? "pill pill-err mono" : "pill pill-info mono" }, m.action.toUpperCase()),
          m.ws ? h("span", { className: "mono" }, m.ws) : h("span", null, "Repository Action")
        ),
        closeBtn
      ),
      h(
        "div",
        { className: "modal-body" },
        h(
          "div",
          { className: "muted", id: "modal-stale-note" },
          m.phase === "done"
            ? "Execution finished. Refreshing workspace state…"
            : "Two-step confirmation: run a dry-run preview to inspect exact effects before executing."
        ),
        form,
        m.executeResult
          ? renderEffectsBlock(m.executeResult, false)
          : m.previewResult
            ? renderEffectsBlock(m.previewResult, true)
            : null
      ),
      footer
    )
  );
  backdrop.addEventListener("click", (e) => {
    if (e.target === backdrop && !m.loading) {
      modal = null;
      render();
    }
  });
  return backdrop;
}

function render(): void {
  const root = document.getElementById("app");
  if (!root) return;

  const blocking = getBlockingOps();
  const mainChildren: Array<Node | null> = [];

  if (state?.ok) {
    if (blocking.length > 0 && activeTab !== "leases") {
      const inspectBtn = h("button", { type: "button", className: "btn btn-xs btn-danger" }, "Inspect Ops");
      inspectBtn.addEventListener("click", () => {
        activeTab = "leases";
        render();
      });
      const askBtn = canSendMessage
        ? h("button", { type: "button", className: "btn btn-xs" }, "Diagnose in Chat")
        : null;
      if (askBtn) {
        askBtn.addEventListener("click", () => void sendDoctorMessage(blocking.length));
      }
      mainChildren.push(
        h(
          "div",
          { className: "banner banner-err" },
          h(
            "div",
            { className: "banner-text" },
            h("strong", null, `${blocking.length} blocking op${blocking.length === 1 ? "" : "s"}`),
            "detected (needs_doctor / pending). Review before mutating affected workspaces."
          ),
          h("div", { style: "display:flex;gap:6px" }, askBtn, inspectBtn)
        )
      );
    }

    switch (activeTab) {
      case "workspaces":
        mainChildren.push(renderWorkspacesTab());
        break;
      case "pins":
        mainChildren.push(renderPinsTab());
        break;
      case "leases":
        mainChildren.push(renderLeasesTab());
        break;
      case "deleted":
        mainChildren.push(renderDeletedTab());
        break;
    }
  } else {
    mainChildren.push(renderDiagnostic());
  }

  const shell = h(
    "div",
    { className: "studio-shell" },
    loadingState || deletedLoading ? h("div", { className: "loading-bar" }) : null,
    renderHeader(),
    state?.ok ? renderTabs() : null,
    h("main", { className: "main-content" }, ...mainChildren),
    renderDiffDrawer(),
    renderActionModal(),
    toastMsg
      ? h(
          "div",
          {
            className:
              toastMsg.kind === "ok"
                ? "toast toast-ok"
                : toastMsg.kind === "err"
                  ? "toast toast-err"
                  : "toast",
          },
          toastMsg.text
        )
      : null
  );

  root.replaceChildren(shell);
}

// --- Keyboard shortcuts ---
document.addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    if (modal && !modal.loading) {
      modal = null;
      render();
    } else if (diffDrawer.open) {
      diffDrawer.open = false;
      render();
    }
  }
});

// --- MCP App SDK Lifecycle (handlers MUST register before app.connect()) ---

app.ontoolinput = (params) => {
  const args = (params?.arguments || {}) as Record<string, unknown>;
  if (typeof args.cwd === "string" && args.cwd.trim()) {
    lastCwd = args.cwd.trim();
  }
  if (!state) {
    loadingState = true;
    render();
  }
};

app.ontoolresult = (result) => {
  hasInitialResult = true;
  loadingState = false;
  const parsed = parseStructured<StudioState>(result as ToolResultLike);
  if (parsed) {
    state = parsed;
    if (parsed.git_root) lastCwd = parsed.git_root;
    if (Array.isArray(parsed.deleted) && parsed.deleted.length > 0) {
      deletedLoaded = true;
    }
  } else {
    state = {
      ok: false,
      error: "INVALID_TOOL_RESULT",
      message: "Tool result did not contain valid StudioState JSON.",
    };
  }
  render();
};

app.ontoolcancelled = () => {
  loadingState = false;
  render();
};

app.onhostcontextchanged = (ctx) => {
  if (ctx?.theme) applyDocumentTheme(ctx.theme);
  if (ctx?.styles?.variables) applyHostStyleVariables(ctx.styles.variables);
};

async function init(): Promise<void> {
  render();
  try {
    await app.connect();
    const ctx = app.getHostContext();
    if (ctx?.theme) applyDocumentTheme(ctx.theme);
    if (ctx?.styles?.variables) applyHostStyleVariables(ctx.styles.variables);

    const caps = app.getHostCapabilities();
    canAttachContext = Boolean(caps?.updateModelContext);
    canSendMessage = Boolean(caps?.message);
    canCallServerTools = caps?.serverTools !== undefined ? Boolean(caps.serverTools) : true;
    render();

    // Entrypoint launches usually push ontoolresult immediately after connect.
    // Fallback to app_studio_state only if no result arrives within 450ms.
    setTimeout(() => {
      if (!hasInitialResult && canCallServerTools) {
        void refreshState();
      }
    }, 450);
  } catch (err) {
    state = {
      ok: false,
      error: "CONNECT_FAILED",
      message: String((err as Error)?.message || err),
    };
    render();
  }
}

void init();
