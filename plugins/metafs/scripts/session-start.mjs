import fs from "node:fs";
import { buildSessionContext } from "./metafs-lib.mjs";

const emit = (obj) => process.stdout.write(`${JSON.stringify(obj)}\n`);

try {
  const raw = fs.readFileSync(0, "utf8").trim();
  const input = raw ? JSON.parse(raw) : {};
  const workspacePaths = Array.isArray(input.workspacePaths) ? input.workspacePaths : [];
  const systemMessage = buildSessionContext(input.cwd || workspacePaths[0] || "", { harness: "agy" });
  emit(systemMessage ? { injectSteps: [{ systemMessage: { systemMessage } }] } : {});
} catch {
  emit({});
}
