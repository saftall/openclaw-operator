// Minimal Gateway WebSocket client (Node's own WebSocket) and a Gateway starter. Nothing here changes OpenClaw.
import { spawn, execFile } from "node:child_process";
import { mkdirSync, writeFileSync, readFileSync, createWriteStream, existsSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { setTimeout as sleep } from "node:timers/promises";
export { sleep };
export const OC = process.env.OC_ENTRY;
export const TOKEN = "proof-local-token";
export function gateway(name, port, extra = {}, env = {}) {
  const root = `/tmp/gw-${name}`; mkdirSync(`${root}/state`, { recursive: true, mode: 0o700 }); mkdirSync(`${root}/home`, { recursive: true, mode: 0o700 });
  const cfg = `${root}/state/openclaw.json`;
  if (!existsSync(cfg)) writeFileSync(cfg, JSON.stringify({ gateway: { mode: "local", port, auth: { mode: "token", token: TOKEN } }, ...extra }), { mode: 0o600 });
  // The CI runner is itself a systemd service. Its markers would make the Gateway exit and wait for a supervisor that is not there.
  const plain = Object.fromEntries(Object.entries(process.env).filter(([k]) => !/^(INVOCATION_ID|SYSTEMD_EXEC_PID|JOURNAL_STREAM|NOTIFY_SOCKET|LAUNCH_.*|XPC_SERVICE_NAME|OPENCLAW_SYSTEMD_UNIT|OPENCLAW_SERVICE_.*|OPENCLAW_SUPERVISOR.*)$/.test(k)));
  const e = { ...plain, HOME: `${root}/home`, OPENCLAW_STATE_DIR: `${root}/state`, OPENCLAW_CONFIG_PATH: cfg, OPENCLAW_DISABLE_BONJOUR: "1", OPENCLAW_NO_AUTO_UPDATE: "1", DO_NOT_TRACK: "1", ...env };
  const log = `${root}/gw.log`; const out = createWriteStream(log, { flags: "a" });
  const p = spawn("node", [OC, "gateway", "--allow-unconfigured", "--bind", "loopback", "--port", String(port)], { env: e });
  p.stdout.pipe(out, { end: false }); p.stderr.pipe(out, { end: false });
  writeFileSync(log, ""); const text = () => readFileSync(log, "utf8").replace(/\x1b\[[0-9;]*m/g, "");
  const ready = () => (text().match(/\[gateway\] ready/g) ?? []).length;
  let exited; p.on("exit", (code, signal) => { exited = signal ?? code; });
  return { name, port, root, env: e, p, text, ready, exited: () => exited,
    async waitReady(n = 1, ms = 240000) { const t = Date.now(); while (ready() < n) { if (Date.now() - t > ms) { console.log(text().slice(-3000)); throw new Error("gateway not ready"); } await sleep(250); } },
    health: async () => { try { const r = await fetch(`http://127.0.0.1:${port}/healthz`, { signal: AbortSignal.timeout(1000) }); return r.status === 200; } catch { return false; } },
    cli: (args) => new Promise((res) => execFile("node", [OC, ...args], { env: e, maxBuffer: 1 << 26 }, (err, stdout, stderr) => res({ code: err?.code ?? 0, stdout, stderr }))),
    stop: () => p.kill("SIGTERM") };
}
export async function connect(port, { scopes = ["operator.admin", "operator.read", "operator.write"], onEvent } = {}) {
  const ws = new WebSocket(`ws://127.0.0.1:${port}`); const waiting = new Map();
  const request = (method, params) => new Promise((resolve) => { const id = randomUUID(); waiting.set(id, resolve); ws.send(JSON.stringify({ type: "req", id, method, params })); });
  const hello = await new Promise((resolve, reject) => {
    ws.onerror = (e) => reject(new Error(`ws error ${e.message ?? ""}`));
    ws.onclose = (e) => { for (const r of waiting.values()) r({ ok: false, error: { code: "CLOSED", message: `socket closed ${e.code} ${e.reason}` } }); waiting.clear(); };
    ws.onmessage = async (m) => { const f = JSON.parse(m.data);
      if (f.type === "event" && f.event === "connect.challenge") {
        const r = await request("connect", { minProtocol: Number(process.env.PROTO_MIN ?? 3), maxProtocol: Number(process.env.PROTO_MAX ?? 9), client: { id: "gateway-client", displayName: "proof", version: "1", platform: "linux", mode: "backend" }, role: "operator", scopes, auth: { token: TOKEN } });
        return r.ok ? resolve(r.payload) : reject(new Error(JSON.stringify(r.error)));
      }
      if (f.type === "event") return onEvent?.(f);
      if (f.type === "res") { waiting.get(f.id)?.(f); waiting.delete(f.id); } };
  });
  return { request, hello, close: () => ws.close() };
}
