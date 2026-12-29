// openclaw#192088: what config.patch answers when a change needs a Gateway restart, and whether the Gateway then restarts.
// Every case runs against the published package. "cli" = `openclaw gateway call config.patch`; "other" = a WebSocket client (id gateway-client, mode backend).
import { gateway, connect, sleep, TOKEN } from "./lib.mjs";
const rows = [];
async function patch(gw, client, label, change, watch = 90000) {
  for (let i = 0; i < 300 && !(await gw.health()); i++) await sleep(200);
  let hash;
  if (client === "cli") { const r = await gw.cli(["gateway", "call", "config.get", "--port", String(gw.port), "--token", TOKEN, "--json"]); const j = JSON.parse(r.stdout); hash = (j.result ?? j.payload ?? j).hash; }
  else { const c = await connect(gw.port); hash = (await c.request("config.get", {})).payload.hash; c.close(); }
  const before = gw.ready(); const params = { raw: JSON.stringify(change), baseHash: hash }; let ans, err; const t0 = Date.now();
  if (client === "cli") {
    const r = await gw.cli(["gateway", "call", "config.patch", "--port", String(gw.port), "--token", TOKEN, "--json", "--params", JSON.stringify(params)]);
    try { const j = JSON.parse(r.stdout); ans = j.result ?? j.payload ?? j; } catch { err = { code: `exit ${r.code}`, message: (r.stderr || r.stdout).trim().slice(0, 500) }; }
  } else { const c = await connect(gw.port); const r = await c.request("config.patch", params); if (r.ok) ans = r.payload; else err = r.error; c.close(); }
  const answered = Date.now() - t0; let down, up;
  while (Date.now() - t0 < (down === undefined ? watch : watch + 120000)) {
    const ok = await gw.health(); const now = Date.now() - t0;
    if (!ok && down === undefined) down = now;
    if (gw.ready() > before && ok) { up = now; break; }
    if (gw.exited() !== undefined) throw new Error(`${label}: the Gateway process ended (${gw.exited()}) and nothing restarted it`);
    await sleep(100);
  }
  const restarted = gw.ready() > before; const s = (ms) => ms === undefined ? "?" : (ms / 1000).toFixed(1); const o = [`--- ${label} [client: ${client}] ${JSON.stringify(change)}`];
  if (err) o.push(`answer: ERROR ${err.code}: ${err.message}`, ...(err.details ? [`        details: ${JSON.stringify(err.details).slice(0, 400)}`] : []));
  else o.push(`answer: ok=${ans.ok} keys=${Object.keys(ans).join(",")}`, `        requiresRestart=${ans.sentinel?.payload?.stats?.requiresRestart} restart=${ans.restart === undefined ? "absent" : JSON.stringify({ ok: ans.restart?.ok, mode: ans.restart?.mode, delayMs: ans.restart?.delayMs })} restartPending=${ans.restartPending === undefined ? "absent" : ans.restartPending}`);
  o.push(`gateway: answered after ${s(answered)} s; ${restarted ? `restarted by itself (stopped answering at ${s(down)} s, ready again at ${s(up)} s)` : (down === undefined ? `kept answering, no restart in the ${watch / 1000} s I watched` : `stopped answering at ${s(down)} s and did not come back`)}`); console.log(o.join("\n"));
  rows.push([label, client, err ? `error ${err.code}` : "ok", ans?.sentinel?.payload?.stats?.requiresRestart ?? "-", ans ? (ans.restart === undefined ? "absent" : `present (mode ${ans.restart?.mode ?? "?"})`) : "-", ans ? (ans.restartPending === undefined ? "absent" : String(ans.restartPending)) : "-", restarted ? `yes, after ${s(down)} s` : (down === undefined ? `no (watched ${watch / 1000} s)` : "stopped, did not come back")]);
}
const off = { gateway: { reload: { mode: "off" } } }, on = { gateway: { reload: { mode: "hybrid" } } }; const key = (n) => ({ env: { vars: { [n]: "1" } } });
const w = process.argv[2]; const port = w === "cli" ? 18811 : 18821; const a = gateway(`cfg-${w}-a`, port), b = gateway(`cfg-${w}-b`, port + 5); // two independent Gateways, so the cases do not touch each other
await Promise.all([a.waitReady(), b.waitReady()]); await sleep(30000);
await Promise.all([(async () => {
  await patch(a, w, "0 ordinary key, hybrid (control)", key("PROBE_HOT_1"), 60000);
  await patch(a, w, "1 restart-class key, hybrid", key("OTEL_PROBE_1"));
})(), (async () => {
  await patch(b, w, "(set reload mode off)", off, 20000);
  await patch(b, w, "2 restart-class key, reload off", key("OTEL_PROBE_2"), 90000);
  if (w !== "cli") await patch(b, "cli", "(restart-class key saved by the CLI, reload off)", key("OTEL_PROBE_3"), 20000);
  await patch(b, w, "3 reload back to hybrid while a change waits", on);
})()]);
console.log("\n| Case | Client | Answer | requiresRestart | restart | restartPending | Gateway restarts itself |\n|---|---|---|---|---|---|---|");
for (const r of rows.sort((x, y) => x[0].localeCompare(y[0]))) console.log(`| ${r.join(" | ")} |`);
for (const gw of [a, b]) { console.log(`\nGateway ${gw.name}, reload and restart lines:`); console.log(gw.text().split("\n").filter((l) => /\[reload\]|restart mode|restarting gateway|\[gateway\] ready|lifecycle lease/.test(l)).map((l) => l.replace(/^\d{4}-\d\d-\d\dT/, "").slice(0, 230)).join("\n")); gw.stop(); }
await sleep(1500); process.exit(0);
