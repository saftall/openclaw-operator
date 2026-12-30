// Input through computer.act on a real Linux node host: two real X windows report what they received. Setup is the same as node-host.mjs.
// xev prints every X event its window gets; xterm runs `cat` into a file.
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

const X = "/tmp/xev.log", T = "/tmp/typed.txt"; writeFileSync(X, ""); writeFileSync(T, "");
const { openSync } = await import("node:fs"); const fd = openSync(X, "a");
spawn("stdbuf", ["-oL", "xev", "-geometry", "400x300+700+200"], { stdio: ["ignore", fd, fd] }); spawn("xterm", ["-geometry", "80x24+60+300", "-e", "sh", "-c", `cat > ${T}`], { stdio: "ignore" }); await sleep(3000);
const win = (name) => { const o = execFileSync("xwininfo", ["-name", name], { encoding: "utf8" }); const g = (k) => Number(new RegExp(`${k}:\\s+(-?\\d+)`).exec(o)[1]); return { x: g("Absolute upper-left X"), y: g("Absolute upper-left Y"), w: g("Width"), h: g("Height") }; };
const xt = execFileSync("sh", ["-c", "xwininfo -root -tree | grep -i xterm | head -1"], { encoding: "utf8" }); const id = /0x[0-9a-f]+/.exec(xt)[0]; const o = execFileSync("xwininfo", ["-id", id], { encoding: "utf8" }); const g = (k) => Number(new RegExp(`${k}:\\s+(-?\\d+)`).exec(o)[1]);
const ev = win("Event Tester"), term = { x: g("Absolute upper-left X"), y: g("Absolute upper-left Y"), w: g("Width"), h: g("Height") }; console.log("xev window", JSON.stringify(ev), "xterm window", JSON.stringify(term));
const executionId = randomUUID(); let bad = 0;
const act = async (action, params) => { const s = await invoke("screen.snapshot", { executionId }); if (!s.ok) await fail("snapshot " + JSON.stringify(s.error)); const p = s.payload?.payload ?? JSON.parse(s.payload.payloadJSON);
  const pointer = action === "type" || action === "key" ? {} : { displayFrameId: p.displayFrameId }; // type and key are closed objects without displayFrameId
  return invoke("computer.act", { executionId, action, ...pointer, refWidth: p.width, ...params }); };
const events = (t) => { const c = {}; for (const m of t.matchAll(/^(ButtonPress|ButtonRelease|MotionNotify|KeyPress) event[\s\S]*?(?=\n\n|$(?![\s\S]))/gm)) { const b = /button (\d)/.exec(m[0])?.[1]; const k = /keysym 0x[0-9a-f]+, (\w+)/.exec(m[0])?.[1]; const n = m[1] + (m[1].startsWith("Button") ? " " + b : k ? " " + k : ""); c[n] = (c[n] ?? 0) + 1; } return c; };
const at = { x: ev.x + 120, y: ev.y + 120 };
const step = async (name, action, params, want) => { const mark = readFileSync(X, "utf8").length; const r = await act(action, params); await sleep(700); const got = events(readFileSync(X, "utf8").slice(mark)); const ok = r.ok && Object.entries(want).every(([k, n]) => (typeof n === "number" ? got[k] === n : (got[k] ?? 0) > 0)); if (!ok) bad++;
  delete got.MotionNotify; console.log(`| ${name} | ${r.ok ? "ok" : JSON.stringify(r.error).slice(0, 200)} | ${Object.entries(got).map(([k, n]) => `${n}x ${k}`).join(", ") || "-"} | ${ok} |`); };
console.log("| computer.act | answer | what the window received | as expected |\n|---|---|---|---|");
await step("left_click", "left_click", at, { "ButtonPress 1": 1, "ButtonRelease 1": 1 });
await step("right_click", "right_click", at, { "ButtonPress 3": 1, "ButtonRelease 3": 1 });
await step("double_click", "double_click", at, { "ButtonPress 1": 2, "ButtonRelease 1": 2 });
await step("scroll down 3", "scroll", { ...at, scrollDirection: "down", scrollAmount: 3 }, { "ButtonPress 5": 3 });
await step("left_click_drag", "left_click_drag", { fromX: at.x, fromY: at.y, x: at.x + 100, y: at.y + 60, durationMs: 300 }, { "ButtonPress 1": 1, "ButtonRelease 1": 1, MotionNotify: true });
await step("key Escape", "key", { keys: "Escape" }, { "KeyPress Escape": 1 });
const click = await act("left_click", { x: term.x + 200, y: term.y + 100 }); await sleep(500); const text = "Hello node 039, a_b/c (x)!"; const ty = await act("type", { text }); await sleep(500); const ent = await act("key", { keys: "Return" }); await sleep(1000);
const typed = readFileSync(T, "utf8"); const same = typed === text + "\n"; if (!same) bad++; console.log(`| click into xterm, type, Return | ${[click, ty, ent].map((r) => (r.ok ? "ok" : JSON.stringify(r.error).slice(0, 160))).join(", ")} | ${JSON.stringify(typed)} | ${same} |`);
await invoke("computer.act", { executionId, action: "__close_execution", reason: "completion" });
console.log(`steps not as expected: ${bad}`); c.close(); node.kill("SIGTERM"); gw.stop(); await sleep(1500); process.exit(bad ? 1 : 0);
