import fs from "node:fs";
import { isMetaFsRepoSync, runMetafsJsonSync } from "./metafs-lib.mjs";

function readStdin() {
  try {
    return fs.readFileSync(0, "utf8");
  } catch {
    return "";
  }
}

function emit(obj) {
  process.stdout.write(`${JSON.stringify(obj)}\n`);
}

function formatInsideWorkspace() {
  const nodeId = process.env.METAFS_NODE_ID;
  const slot = process.env.METAFS_SLOT || "null";
  const ns = process.env.METAFS_NAMESPACE || "n/a";
  const portBase = process.env.METAFS_PORT_BASE || "";
  const portStride = process.env.METAFS_PORT_STRIDE || "";
  const bindingsFile = process.env.METAFS_BINDINGS_FILE || "";
  let portsSummary = "";
  if (bindingsFile && fs.existsSync(bindingsFile)) {
    try {
      const b = JSON.parse(fs.readFileSync(bindingsFile, "utf8"));
      const entries = b?.ports && typeof b.ports === "object" ? Object.entries(b.ports) : [];
      if (entries.length > 0) {
        portsSummary = ` ports=[${entries.map(([k, v]) => `${k}:${v?.value ?? v}`).join(",")}]`;
      }
    } catch {
      // ignore unreadable bindings file
    }
  }
  const rangeStr =
    portBase && portStride ? ` port_range=${portBase}..${Number(portBase) + Number(portStride) - 1}` : "";
  return [
    `[metafs] Active isolated workspace: node=${nodeId} slot=${slot} ns=${ns}${rangeStr}${portsSummary}`,
    bindingsFile ? `[metafs] Bindings file (0444): ${bindingsFile}` : null,
    "[metafs] Load skill `metafs-workspace` before starting servers/builds or mutating files; never run `git init` in work/.",
  ]
    .filter(Boolean)
    .join("\n");
}

function main() {
  const raw = readStdin();
  let input = {};
  try {
    input = raw.trim() ? JSON.parse(raw) : {};
  } catch {
    emit({});
    return;
  }

  if (process.env.METAFS_NODE_ID) {
    emit({
      injectSteps: [{ systemMessage: { systemMessage: formatInsideWorkspace() } }],
    });
    return;
  }

  const workspacePaths = Array.isArray(input.workspacePaths) ? input.workspacePaths : [];
  const targetDir = input.cwd || workspacePaths[0];
  if (!targetDir) {
    emit({});
    return;
  }

  const probe = isMetaFsRepoSync(targetDir);
  if (!probe.initialized) {
    emit({});
    return;
  }

  const workspaces = Array.isArray(probe.lsRes?.json?.data?.workspaces)
    ? probe.lsRes.json.data.workspaces
    : [];
  const leasesRes = runMetafsJsonSync(["leases"], probe.gitRoot, 1500);
  const opsRes = runMetafsJsonSync(["ops"], probe.gitRoot, 1500);

  const leases = Array.isArray(leasesRes.json?.data?.leases) ? leasesRes.json.data.leases : [];
  const activeLeases = leases.filter((l) => l && (l.alive_status === "alive" || l.alive_status === "indeterminate"));
  const resourceLocks = Array.isArray(leasesRes.json?.data?.resource_locks) ? leasesRes.json.data.resource_locks : [];
  const activeLocks = resourceLocks.filter((l) => l && (l.alive_status === "alive" || l.alive_status === "indeterminate"));
  const ops = Array.isArray(opsRes.json?.data?.ops) ? opsRes.json.data.ops : [];
  const blockingOps = ops.filter((o) => o.status === "needs_doctor" || o.status === "in_progress" || o.status === "pending");

  const wsSummary =
    workspaces.length === 0
      ? "none"
      : workspaces
          .slice(0, 8)
          .map((w) => `${w.name}(slot=${w.slot ?? "-"},state=${w.state})`)
          .join(", ") + (workspaces.length > 8 ? ` (+${workspaces.length - 8} more)` : "");

  const lines = [
    `[metafs] Repo initialized (${probe.gitRoot}): workspaces=${workspaces.length} [${wsSummary}], active_leases=${activeLeases.length}, active_locks=${activeLocks.length}, blocking_ops=${blockingOps.length}`,
    blockingOps.length > 0
      ? `[metafs] WARNING: ${blockingOps.length} blocking op(s) present; inspect via metafs_overview or run \`metafs sys doctor --repair\`.`
      : null,
    `[metafs] Parallel/swarm rule: NEVER use \`git worktree add\` or \`swarm(workspace: "share"|"branch")\`. Call \`metafs_prepare_worker\` + spawn with \`workspace: "inherit"\` (load skill \`metafs-swarm\`).`,
  ].filter(Boolean);

  emit({
    injectSteps: [{ systemMessage: { systemMessage: lines.join("\n") } }],
  });
}

try {
  main();
} catch {
  emit({});
}
