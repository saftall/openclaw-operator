// Screenshots of a paired packaged OpenClaw.app through the agent's computer tool. Usage: app-shot.ts <calls> <out file without extension>
import { spawnSync } from "node:child_process";
import { writeFile } from "node:fs/promises";
import { createComputerTool } from "../../src/agents/tools/computer-tool.js";
import { listNodes } from "../../src/agents/tools/nodes-utils.js";
import { captureRuntimeConfigAsyncReader } from "../../src/config/config.js";

const [calls, out] = [Number(process.argv[2]), process.argv[3]!];
await captureRuntimeConfigAsyncReader()();
const nodes = (await listNodes({ timeoutMs: 30_000 })).filter((node) => node.connected === true);
for (const node of nodes) {
  const use = node.computerUse as { provider?: unknown; actions?: string[] } | undefined;
  console.log(`node: platform=${node.platform} permissions=${JSON.stringify(node.permissions)} commands=${JSON.stringify((node.commands ?? []).filter((c) => /screen|computer/.test(c)))} provider=${JSON.stringify(use?.provider)} actions=${use?.actions?.length ?? 0}`);
}
const node = nodes[0];
if (!node) throw new Error("no connected node");
const tool = createComputerTool();
let ok = 0, last = "", type = "";
const started = Date.now();
for (let i = 0; i < calls; i++) {
  try {
    const result = await tool.execute(`shot-${i}`, { action: "screenshot", node: node.nodeId, timeoutMs: 30_000 });
    const image = result.content.find((block) => block.type === "image");
    if (!image || image.type !== "image") throw new Error(`no image: ${JSON.stringify(result.content).slice(0, 300)}`);
    ok++; last = image.data; type = image.mimeType;
    if (i === 0 && process.env.AFTER_FIRST) spawnSync("bash", ["-c", process.env.AFTER_FIRST], { stdio: "inherit" });
  } catch (error) {
    console.log(`screenshot ${i + 1}: ${String((error as Error).message ?? error).slice(0, 500)}`);
    if (i >= 1) break;
  }
}
console.log(`screenshots: ${ok} of ${calls} ok in ${Date.now() - started} ms`);
if (last) { const file = `${out}.${type === "image/jpeg" ? "jpg" : "png"}`; await writeFile(file, Buffer.from(last, "base64")); console.log(`saved ${file}, ${Buffer.from(last, "base64").length} bytes`); }
process.exit(ok === calls ? 0 : 1);
