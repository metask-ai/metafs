import fs from "node:fs";
import { evaluatePreToolUse } from "./metafs-lib.mjs";

const emit = (obj) => process.stdout.write(`${JSON.stringify(obj)}\n`);

function appendDebugLog(rec) {
  const logPath = process.env.METAFS_PLUGIN_HOOK_LOG;
  if (!logPath) return;
  try {
    fs.appendFileSync(logPath, `${JSON.stringify(rec)}\n`, "utf8");
  } catch {
    // best effort only
  }
}

try {
  const raw = fs.readFileSync(0, "utf8").trim();
  const input = raw ? JSON.parse(raw) : {};
  const tc = input.toolCall && typeof input.toolCall === "object" ? input.toolCall : {};
  const toolName = String(tc.name || "");
  const args = tc.args && typeof tc.args === "object" ? tc.args : {};
  const meta = {};
  const result = evaluatePreToolUse(
    {
      harness: "agy",
      toolName,
      args,
      cwd: input.cwd || "",
      workspacePaths: input.workspacePaths,
      conversationId: input.conversationId,
      transcriptPath: input.transcriptPath,
    },
    meta
  );
  appendDebugLog({
    ts: Date.now(),
    conv: input.conversationId || "",
    tool: toolName,
    ...(meta.advisory ? { advisory: true } : {}),
    ...(meta.jailed
      ? { jailed: true, jailWs: meta.jailWs || "", decision: result.decision, overwritten: Boolean(result.overwrite) }
      : { matched: meta.matched ?? null, initialized: Boolean(meta.initialized), decision: result.decision }),
  });
  const agyOut = { decision: result.decision };
  if (result.reason !== undefined) agyOut.reason = result.reason;
  if (result.overwrite !== undefined) agyOut.overwrite = result.overwrite;
  emit(agyOut);
} catch {
  emit({ decision: "allow" });
}
