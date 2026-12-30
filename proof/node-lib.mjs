// Pairs one real node host (openclaw node run, plugin cua-computer enabled) with a real Gateway. Linux and Windows.
import { spawn, execFileSync } from "node:child_process"; import { readFileSync, readdirSync, mkdirSync, writeFileSync, createWriteStream } from "node:fs"; import { randomUUID } from "node:crypto"; import { dirname, join, resolve } from "node:path"; import { pathToFileURL, fileURLToPath } from "node:url";
import { gateway, connect, sleep, OC, TOKEN } from "./lib.mjs";
export { sleep, OC }; const here = dirname(fileURLToPath(import.meta.url)); const PORT = 18840; const plugins = { plugins: { entries: { "cua-computer": { enabled: true } } } };
export const driverOf = (oc) => { const pkg = dirname(oc); for (const r of [join(pkg, "node_modules"), dirname(pkg)]) try { return JSON.parse(readFileSync(join(r, "@trycua/cua-driver/package.json"), "utf8")).version; } catch {} return "not found"; };
export async function setup() {
  const gw = gateway("node", PORT, plugins); await gw.waitReady(); const root = resolve("/tmp/nh"), rep = join(root, "reports"); for (const d of ["state", "home", "reports"]) mkdirSync(join(root, d), { recursive: true, mode: 0o700 });
  writeFileSync(join(root, "state/openclaw.json"), JSON.stringify({ gateway: { mode: "remote", remote: { url: `ws://127.0.0.1:${PORT}`, token: TOKEN } }, ...plugins }), { mode: 0o600 });
  const preload = pathToFileURL(join(here, "count-preload.mjs")); preload.searchParams.set("dir", rep);
  const env = { ...process.env, ...(process.platform === "win32" ? {} : { HOME: join(root, "home") }), OPENCLAW_STATE_DIR: join(root, "state"), OPENCLAW_CONFIG_PATH: join(root, "state/openclaw.json"), OPENCLAW_GATEWAY_TOKEN: TOKEN, NODE_OPTIONS: `--import=${preload.href}` };
  const log = join(root, "node.log"); writeFileSync(log, ""); const out = createWriteStream(log, { flags: "a" }); let node, me;
  const start = (oc, more) => { node = spawn("node", [oc, "node", "run", "--host", "127.0.0.1", "--port", String(PORT), "--display-name", "proof-node"], { env: { ...env, ...more } }); node.stdout.pipe(out, { end: false }); node.stderr.pipe(out, { end: false }); };
  const c = await connect(PORT, { scopes: ["operator.admin", "operator.read", "operator.write", "operator.pairing"] });
  const fail = (why) => { console.log("FAILED:", why, "\n--- node log\n" + readFileSync(log, "utf8").slice(-3500), "\n--- gateway log\n" + gw.text().slice(-2500)); node?.kill("SIGTERM"); process.exit(1); };
  const list = async () => ((await c.request("node.list", {})).payload?.nodes ?? []).find((x) => x.connected && (x.commands ?? []).includes("screen.snapshot"));
  const stop = async () => { node.kill("SIGTERM"); for (let i = 0; i < 40 && await list(); i++) await sleep(500); };
  const run = async (oc, more = {}) => { start(oc, more); me = undefined; for (let i = 0; i < 90 && !me; i++) {
      for (const kind of ["device", "node"]) { const l = await c.request(`${kind}.pair.list`, {}); for (const r of l.payload?.pending ?? []) { const a = await c.request(`${kind}.pair.approve`, { requestId: r.requestId }); console.log(`approve ${kind} pairing: ${a.ok ? "ok" : JSON.stringify(a.error)}`); } }
      me = await list(); if (i === 30 && !me) { node.kill("SIGTERM"); await sleep(1500); start(oc, more); } await sleep(1000); }
    if (!me) fail("no connected node with screen.snapshot"); return me; };
  const snapshot = async () => { const r = await c.request("node.invoke", { nodeId: me.nodeId, command: "screen.snapshot", params: {}, timeoutMs: 45000, idempotencyKey: randomUUID() }); return r.ok ? { ok: true, image: r.payload?.payload ?? JSON.parse(r.payload?.payloadJSON ?? "{}") } : { ok: false, error: r.error }; };
  let asked = 0; const count = async () => { const id = `${++asked}.ask`; writeFileSync(join(rep, id), ""); let last = []; for (let i = 0; i < 900; i++) { await sleep(200); last = readdirSync(rep).filter((f) => f.startsWith(id + ".") && f.endsWith(".json")).map((f) => JSON.parse(readFileSync(join(rep, f), "utf8"))); const hit = last.find((x) => x.driver); if (hit) return hit; }
    const open = readdirSync(rep).filter((f) => f.startsWith(id + ".") && f.endsWith(".begin")).map((f) => f.split(".")[2]).filter((p) => !last.some((x) => String(x.pid) === p)); return { stuck: open, answered: last }; };
  const osHandles = (pid) => process.platform === "win32" ? Number(execFileSync("powershell", ["-NoProfile", "-Command", `(Get-Process -Id ${pid}).HandleCount`]).toString().trim()) : readdirSync(`/proc/${pid}/fd`).length;
  const end = async () => { c.close(); node.kill("SIGTERM"); gw.stop(); await sleep(1500); };
  return { gw, run, stop, snapshot, count, osHandles, fail, end, nodeLog: () => readFileSync(log, "utf8"), pid: () => node.pid };
}
