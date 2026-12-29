// openclaw#223804: a real Linux node host (published openclaw, plugin cua-computer enabled) answering screen.snapshot through node.invoke.
// Counts libuv async handles inside the node host process with Node's own diagnostic report (SIGUSR2).
import { spawn, execFileSync } from "node:child_process"; import { readFileSync, readdirSync, mkdirSync, writeFileSync, createWriteStream, rmSync } from "node:fs"; import { createHash, randomUUID } from "node:crypto";
import { dirname, join } from "node:path"; import { gateway, connect, sleep, OC, TOKEN } from "./lib.mjs";
const pkgRoot = dirname(OC); const mods = dirname(pkgRoot); const PORT = 18840;
const drv = (n = "cua-driver") => { for (const r of [join(pkgRoot, "node_modules"), mods]) { try { readFileSync(join(r, "@trycua", n, "package.json")); return join(r, "@trycua", n); } catch {} } throw new Error("driver not found " + n); };
const version = JSON.parse(readFileSync(join(drv(), "package.json"))).version;
const manifest = join(pkgRoot, "dist/extensions/cua-computer/package.json"); const j = JSON.parse(readFileSync(manifest, "utf8"));
console.log(`openclaw ${JSON.parse(readFileSync(join(pkgRoot, "package.json"))).version}, @trycua/cua-driver ${version} (plugin pins ${j.dependencies["@trycua/cua-driver"]}), Node ${process.version}`);
if (j.dependencies["@trycua/cua-driver"] !== version) { // same edit a version bump makes in the repository
  j.dependencies["@trycua/cua-driver"] = version; const plat = "linux-x64-gnu"; const rec = j.cuaDriverArtifacts[plat].files;
  const swaps = [["\"@trycua/cua-driver\":`0.37.0`", `"@trycua/cua-driver":\`${version}\``]];
  for (const n of Object.keys(rec)) { const now = createHash("sha256").update(readFileSync(join(drv(`cua-driver-${plat}`), n))).digest("hex"); swaps.push([rec[n], now]); rec[n] = now; }
  writeFileSync(manifest, JSON.stringify(j, null, 2)); // the build also inlines this manifest in dist/driver-artifacts-*.mjs
  for (const f of readdirSync(join(pkgRoot, "dist")).filter((x) => /^driver-artifacts-.*\.mjs$/.test(x))) { let t = readFileSync(join(pkgRoot, "dist", f), "utf8"); const hits = swaps.map(([a, b]) => { const n = t.split(a).length - 1; t = t.replaceAll(a, b); return n; }); writeFileSync(join(pkgRoot, "dist", f), t); if (Math.max(...hits)) console.log(`test edit in ${f}: pin and linux-x64-gnu digests set to ${version} (${hits.join("+")} replacements)`); } }
const plugins = { plugins: { entries: { "cua-computer": { enabled: true } } } };
const gw = gateway("nodehost", PORT, plugins); await gw.waitReady();
const doc = await gw.cli(["doctor", "--lint", "--only", "cua-computer/driver-artifacts"]); console.log("doctor cua-computer/driver-artifacts:", (doc.stdout + doc.stderr).trim().split("\n").slice(-3).join(" / ").slice(0, 330));
const root = "/tmp/nh"; const rep = `${root}/reports`; for (const d of ["state", "home", "reports"]) mkdirSync(`${root}/${d}`, { recursive: true, mode: 0o700 });
writeFileSync(`${root}/state/openclaw.json`, JSON.stringify({ gateway: { mode: "remote", remote: { url: `ws://127.0.0.1:${PORT}`, token: TOKEN } }, ...plugins }), { mode: 0o600 });
const env = { ...process.env, HOME: `${root}/home`, OPENCLAW_STATE_DIR: `${root}/state`, OPENCLAW_CONFIG_PATH: `${root}/state/openclaw.json`, OPENCLAW_GATEWAY_TOKEN: TOKEN, NODE_OPTIONS: `--expose-gc --report-on-signal --report-signal=SIGUSR2 --report-directory=${rep} --report-exclude-network` };
const out = createWriteStream(`${root}/node.log`, { flags: "a" }); writeFileSync(`${root}/node.log`, "");
const start = () => { const p = spawn("node", [OC, "node", "run", "--host", "127.0.0.1", "--port", String(PORT), "--display-name", "proof-node"], { env }); p.stdout.pipe(out, { end: false }); p.stderr.pipe(out, { end: false }); return p; };
let node = start(); const fail = async (why) => { console.log("FAILED:", why); console.log("--- node log\n" + readFileSync(`${root}/node.log`, "utf8").slice(-3500)); console.log("--- gateway log\n" + gw.text().slice(-2500)); process.exit(1); };
const c = await connect(PORT, { scopes: ["operator.admin", "operator.read", "operator.write", "operator.pairing"] });
let me; const seen = new Set();
for (let i = 0; i < 60 && !me; i++) {
  for (const kind of ["device", "node"]) { const l = await c.request(`${kind}.pair.list`, {}); if (!l.ok) { if (i === 0) console.log(kind, JSON.stringify(l.error)); continue; }
    for (const r of l.payload.pending ?? []) { const a = await c.request(`${kind}.pair.approve`, { requestId: r.requestId }); const k = kind + r.requestId; if (!seen.has(k)) console.log(`approve ${kind} pairing: ${a.ok ? "ok" : JSON.stringify(a.error)}`); seen.add(k); } }
  const n = await c.request("node.list", {}); me = (n.payload?.nodes ?? []).find((x) => x.connected && (x.commands ?? []).includes("screen.snapshot"));
  if (i === 25) { console.log("nodes so far:", JSON.stringify((n.payload?.nodes ?? []).map((x) => ({ connected: x.connected, commands: x.commands?.length, caps: x.caps })))); node.kill("SIGTERM"); await sleep(1500); node = start(); }
  await sleep(1000); }
if (!me) await fail("no connected node with screen.snapshot");
console.log("node connected; computer commands:", me.commands.filter((x) => /screen|computer/.test(x)).join(", "));
const invoke = (command, params) => c.request("node.invoke", { nodeId: me.nodeId, command, params, timeoutMs: 30000, idempotencyKey: randomUUID() });
const first = await invoke("screen.snapshot", {}); if (!first.ok) await fail("screen.snapshot: " + JSON.stringify(first.error).slice(0, 600));
const pay = first.payload?.payload ?? JSON.parse(first.payload?.payloadJSON ?? "{}"); console.log("first screen.snapshot: ok, fields", Object.keys(pay).join(","), `${pay.width}x${pay.height}`);
const host = readdirSync("/proc").filter((p) => /^\d+$/.test(p)).filter((p) => { try { return /cua_driver_node_runtime\.node/.test(readFileSync(`/proc/${p}/maps`, "utf8")); } catch { return false; } }).map((p) => [Number(p), readFileSync(`/proc/${p}/cmdline`, "utf8").replace(/\0/g, " ").trim().replace(/\/\S*\//g, "").slice(0, 90)]);
console.log("processes that map cua_driver_node_runtime.node:", JSON.stringify(host)); if (!host.length) await fail("no process maps the driver"); const pid = host.find(([, cmd]) => !/gateway/.test(cmd))?.[0] ?? host[0][0];
const count = async () => { rmSync(rep, { recursive: true, force: true }); mkdirSync(rep); process.kill(pid, "SIGUSR2");
  for (let i = 0; i < 200; i++) { await sleep(100); const f = readdirSync(rep)[0]; if (!f) continue; try { const r = JSON.parse(readFileSync(`${rep}/${f}`, "utf8")); const n = (x) => (x.libuv ?? []).filter((h) => h.type === "async").length; return n(r) + (r.workers ?? []).reduce((s, w) => s + n(w), 0); } catch {} } throw new Error("no report"); };
const rss = () => Math.round(Number(/VmRSS:\s+(\d+)/.exec(readFileSync(`/proc/${pid}/status`, "utf8"))[1]) / 1024); const fds = () => readdirSync(`/proc/${pid}/fd`).length;
console.log("| screen.snapshot calls | libuv async handles in the node host | open file descriptors | RSS (MB) |\n|---|---|---|---|"); let done = 1;
console.log(`| ${done} | ${await count()} | ${fds()} | ${rss()} |`);
for (const target of [51, 101, 201, 401]) { while (done < target) { const r = await invoke("screen.snapshot", {}); if (!r.ok) await fail(`call ${done}: ${JSON.stringify(r.error).slice(0, 400)}`); done++; } console.log(`| ${done} | ${await count()} | ${fds()} | ${rss()} |`); }
c.close(); node.kill("SIGTERM"); gw.stop(); await sleep(1500); process.exit(0);
