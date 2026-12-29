import fs from "node:fs";
import {
  detectWorktreeIntercept,
  evaluateJailToolCall,
  isMetaFsRepoSync,
  resolveConversationJail,
} from "./metafs-lib.mjs";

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

function appendDebugLog(rec) {
  const logPath = process.env.METAFS_PLUGIN_HOOK_LOG;
  if (!logPath) return;
  try {
    fs.appendFileSync(logPath, `${JSON.stringify(rec)}\n`, "utf8");
  } catch {
    // best effort only
  }
}

function main() {
  const raw = readStdin();
  let input = {};
  try {
    input = raw.trim() ? JSON.parse(raw) : {};
  } catch {
    emit({ decision: "allow" });
    return;
  }

  const tc = input.toolCall && typeof input.toolCall === "object" ? input.toolCall : {};
  const toolName = String(tc.name || "");
  const args = tc.args && typeof tc.args === "object" ? tc.args : {};

  const jail = resolveConversationJail(input.conversationId, input.transcriptPath);
  if (jail) {
    const workspacePaths = Array.isArray(input.workspacePaths) ? input.workspacePaths : [];
    const callerCwd = input.cwd || workspacePaths[0] || "";
    let result;
    try {
      result = evaluateJailToolCall(toolName, args, jail, callerCwd);
    } catch {
      result = {
        decision: "deny",
        reason: "MetaFS jail: internal guard error (fail-closed).",
      };
    }
    appendDebugLog({
      ts: Date.now(),
      conv: input.conversationId || "",
      tool: toolName,
      jailed: true,
      jailWs: jail.ws || "",
      decision: result.decision,
      overwritten: Boolean(result.overwrite),
    });
    emit(result);
    return;
  }

  const intercept = detectWorktreeIntercept(toolName, args);
  if (!intercept) {
    appendDebugLog({
      ts: Date.now(),
      conv: input.conversationId || "",
      tool: toolName,
      matched: null,
      decision: "allow",
    });
    emit({ decision: "allow" });
    return;
  }

  const workspacePaths = Array.isArray(input.workspacePaths) ? input.workspacePaths : [];
  const targetDir = input.cwd || workspacePaths[0];
  const probe = isMetaFsRepoSync(targetDir, { fast: true });

  if (probe.initialized) {
    appendDebugLog({
      ts: Date.now(),
      conv: input.conversationId || "",
      tool: toolName,
      matched: intercept.kind,
      initialized: true,
      decision: "deny",
    });
    emit({
      decision: "deny",
      reason: intercept.reason,
    });
    return;
  }

  appendDebugLog({
    ts: Date.now(),
    conv: input.conversationId || "",
    tool: toolName,
    matched: intercept.kind,
    initialized: false,
    decision: "allow",
  });
  emit({ decision: "allow" });
}

try {
  main();
} catch {
  emit({ decision: "allow" });
}
