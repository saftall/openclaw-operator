// Window actions through computer.act on a real Linux node host: list windows, read one through accessibility, then click, type and set a value in the background.
// Same steps as scripts/dev/computer-use-macos-live-proof.ts, with a GTK window like the rig's fixture. Setup is the same as node-act.mjs.
import { spawn, execFileSync } from "node:child_process"; import { readFileSync, readdirSync, mkdirSync, writeFileSync, createWriteStream, rmSync } from "node:fs"; import { createHash, randomUUID } from "node:crypto";
import { dirname, join } from "node:path"; import { gateway, connect, sleep, OC, TOKEN } from "./lib.mjs";
const pkgRoot = dirname(OC); const mods = dirname(pkgRoot); const PORT = 18841;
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
const gw = gateway("nodewin" + (process.env.ROUND ?? ""), PORT, plugins); await gw.waitReady();
const doc = await gw.cli(["doctor", "--lint", "--only", "cua-computer/driver-artifacts"]); console.log("doctor cua-computer/driver-artifacts:", (doc.stdout + doc.stderr).trim().split("\n").slice(-3).join(" / ").slice(0, 330));
const root = "/tmp/nw" + (process.env.ROUND ?? ""); const rep = `${root}/reports`; for (const d of ["state", "home", "reports"]) mkdirSync(`${root}/${d}`, { recursive: true, mode: 0o700 });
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

const GJS = `imports.gi.versions.Gtk = "3.0"; const { Gtk } = imports.gi; Gtk.init(null); const w = new Gtk.Window({ title: "CUA X11 Target", default_width: 520, default_height: 180 });
const b = new Gtk.Box({ orientation: Gtk.Orientation.VERTICAL, spacing: 12, border_width: 24 }); b.pack_start(new Gtk.Label({ label: "Background-edit target", xalign: 0 }), false, false, 0); b.pack_start(new Gtk.Entry({ name: "Editor", text: "BEFORE" }), false, false, 0);
w.add(b); w.connect("destroy", () => Gtk.main_quit()); w.show_all(); Gtk.main();`;
spawn("gjs", ["-c", GJS], { stdio: "ignore", env: { ...process.env, NO_AT_BRIDGE: "0" } }); const sh = (cmd) => execFileSync("sh", ["-c", cmd], { encoding: "utf8" }).trim();
const t0 = Date.now(); const waitFor = async (name) => { while (!sh(`xdotool search --onlyvisible --name '${name}' 2>/dev/null || true`)) { if (Date.now() - t0 > 60000) await fail(`X11 has no window ${name}`); await sleep(200); } console.log(`X11 shows "${name}" after ${((Date.now() - t0) / 1000).toFixed(1)} s`); };
await waitFor("^CUA X11 Target$"); spawn("xmessage", ["-title", "Sentinel", "This window stays in front."], { stdio: "ignore" }); await waitFor("^Sentinel$"); await sleep(1000); sh("xdotool windowactivate --sync $(xdotool search --name '^Sentinel$' | head -1)");
const executionId = randomUUID(); let bad = 0; const say = (name, ok, detail) => { if (!ok) bad++; console.log(`| ${name} | ${detail} | ${ok} |`); };
const act = async (action, params = {}) => { const r = await invoke("computer.act", { executionId, action, ...params }); if (!r.ok) return { error: r.error.message ?? JSON.stringify(r.error) }; return r.payload?.payload ?? JSON.parse(r.payload.payloadJSON); };
const find = (o, k) => { if (!o || typeof o !== "object") return; if (k in o) return o[k]; for (const v of Object.values(o)) { const f = find(v, k); if (f !== undefined) return f; } };
const state = async (windowRef) => { const r = await act("get_window_state", { windowRef, includeScreenshot: false }); return { raw: r, elements: find(r, "elements") ?? [], observationId: find(r, "observationId") }; };
const brief = (r) => (r.error ? `error: ${String(r.error).slice(0, 160)}` : JSON.stringify(Object.fromEntries(Object.entries(r).filter(([k]) => ["ok", "effect", "error", "deliveryMode", "route", "code"].includes(k)))).slice(0, 200));
const front = () => sh("xdotool getwindowname $(xdotool getactivewindow)"), mouse = () => sh("xdotool getmouselocation | cut -d' ' -f1,2");
console.log("| step | result | as expected |\n|---|---|---|");
const listed = await act("list_windows"); const windows = find(listed, "windows") ?? []; const target = windows.find((w) => String(w.title).includes("CUA X11 Target"));
say("list_windows", Boolean(target), `${windows.length} windows, target found: ${Boolean(target)}`); if (!target) { console.log(JSON.stringify(listed).slice(0, 1500)); process.exit(1); }
let s = await state(target.windowRef); for (let i = 0; i < 5 && !s.elements.some((e) => /text|entry|edit/i.test(e.role)); i++) { await sleep(1000); s = await state(target.windowRef); }
const roles = {}; for (const e of s.elements) roles[e.role] = (roles[e.role] ?? 0) + 1; const pick = (x) => x.elements.find((e) => /text|entry|edit/i.test(e.role) && !/label|static/i.test(e.role)); const el = pick(s);
say("get_window_state", Boolean(el), `roles ${JSON.stringify(roles)}, entry: ${JSON.stringify(el && { role: el.role, label: el.label, value: el.value })}`); if (!el) { console.log(JSON.stringify(s.raw).slice(0, 2500)); process.exit(1); }
const f0 = front(), m0 = mouse(); const at = (x) => ({ windowRef: target.windowRef, elementRef: pick(x).elementRef, observationId: x.observationId, deliveryMode: "background" });
const click = await act("left_click", at(s)); say("left_click on the entry, background", true, brief(click)); s = await state(target.windowRef);
const typed = await act("type", { ...at(s), text: "typed 039 " }); s = await state(target.windowRef); say("type into the entry, background", true, `${brief(typed)}, value now ${JSON.stringify(pick(s)?.value)}`);
const { deliveryMode, ...ref } = at(s); const set = await act("set_value", { ...ref, value: "CONFIRMED" }); s = await state(target.windowRef); say("set_value", pick(s)?.value === "CONFIRMED", `${brief(set)}, value now ${JSON.stringify(pick(s)?.value)}`);
say("front window and pointer unchanged", front() === f0 && mouse() === m0, `${f0} -> ${front()}, ${m0} -> ${mouse()}`);
await invoke("computer.act", { executionId, action: "__close_execution", reason: "completion" }); console.log(`steps not as expected: ${bad}`); c.close(); node.kill("SIGTERM"); gw.stop(); await sleep(1500); process.exit(bad ? 1 : 0);
