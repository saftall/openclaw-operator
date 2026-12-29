// openclaw#223804: libuv async handles in the Node process that hosts @trycua/cua-driver, counted with Node's own diagnostic report.
// The session is opened the way extensions/cua-computer/src/driver-client.ts opens it.
import { randomUUID } from "node:crypto"; import { readFileSync } from "node:fs";
import { performance } from "node:perf_hooks";
process.report.excludeNetwork = true;
const sdk = await import("@trycua/cua-driver");
const version = JSON.parse(readFileSync(new URL("./node_modules/@trycua/cua-driver/package.json", import.meta.url))).version;
const handles = () => { const l = process.report.getReport().libuv.filter((h) => h.type === "async"); return l.length; };
const rss = () => Math.round(process.memoryUsage().rss / 1024 / 1024);
const mode = sdk.SessionPermissionMode.Unrestricted; const publicSession = `proof-${randomUUID()}`;
const authorization = { allowedModes: [mode], compatibilityMode: mode, unrestrictedAcknowledged: true, maxSessionTtlSeconds: 3600n, maxIdleTtlSeconds: 300n };
const runtime = sdk.CuaDriver.createConfigured({ claudeCodeCompatibility: false, authorization });
const session = sdk.createTrustedSession(runtime, { mode, ttlSeconds: 3600n, idleTtlSeconds: 300n, publicSession });
await session.startSession({ session: publicSession });
const loop = async (n = 2000) => { const t = performance.now(); for (let i = 0; i < n; i++) await new Promise((r) => setImmediate(r)); return ((performance.now() - t) / n * 1000).toFixed(1); };
console.log(`@trycua/cua-driver ${version}, Node ${process.version}, ${process.platform}-${process.arch}`);
console.log("| Calls so far | libuv async handles | RSS (MB) | one event-loop turn (µs) |\n|---|---|---|---|");
const row = async (l) => console.log(`| ${l} | ${handles()} | ${rss()} | ${await loop()} |`);
await row("0 (session started)");
const first = await session.getDesktopState({}); const keys = Object.keys(first).join(",");
for (const total of [100, 200, 400]) { const from = total === 100 ? 1 : total / 2; for (let i = from; i < total; i++) await session.getDesktopState({}); await row(`${total} getDesktopState (what screen.snapshot calls)`); }
if (session.getScreenSize) { for (let i = 0; i < 2000; i++) await session.getScreenSize({}); await row("+ 2000 getScreenSize"); } else console.log("(this version has no session.getScreenSize)");
if (globalThis.gc) { globalThis.gc(); await new Promise((r) => setTimeout(r, 500)); await row("after a forced garbage collection"); }
console.log(`getDesktopState returns: ${keys}`);
await session.endSession({ session: publicSession }); session.close(); await runtime.shutdown(); process.exit(0);
