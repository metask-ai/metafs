import fs from "node:fs";
import { buildSessionContext, buildSubagentContext, evaluatePreToolUse } from "./metafs-lib.mjs";

const emit = (obj) => process.stdout.write(`${JSON.stringify(obj)}\n`);

try {
  const raw = fs.readFileSync(0, "utf8").trim();
  const input = raw ? JSON.parse(raw) : {};
  const modeArg = (process.argv[2] || "").toLowerCase();
  const eventName = String(input.hook_event_name || "");
  const cwd = input.cwd || process.cwd();

  if (modeArg === "session-start" || eventName === "SessionStart") {
    const additionalContext = buildSessionContext(cwd, { harness: "claude" });
    emit(additionalContext ? { hookSpecificOutput: { hookEventName: "SessionStart", additionalContext } } : {});
  } else if (modeArg === "subagent-start" || eventName === "SubagentStart") {
    const additionalContext = buildSubagentContext(cwd);
    emit(additionalContext ? { hookSpecificOutput: { hookEventName: "SubagentStart", additionalContext } } : {});
  } else if (modeArg === "pre-tool-use" || eventName === "PreToolUse") {
    const res = evaluatePreToolUse({
      harness: "claude",
      toolName: String(input.tool_name || ""),
      args: input.tool_input && typeof input.tool_input === "object" ? input.tool_input : {},
      cwd,
    });
    emit(
      res.decision === "deny"
        ? {
            hookSpecificOutput: {
              hookEventName: "PreToolUse",
              permissionDecision: "deny",
              permissionDecisionReason: res.reason,
            },
          }
        : res.decision === "allow" && res.advisory
          ? {
              hookSpecificOutput: {
                hookEventName: "PreToolUse",
                permissionDecision: "allow",
                additionalContext: res.advisory,
              },
            }
          : {}
    );
  } else {
    emit({});
  }
} catch {
  emit({});
}
