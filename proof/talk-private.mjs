// openclaw#210145: what the Gateway logs when the provider puts a private name into error.type or error.code. Same client and Gateway starter as talk-error.mjs.
import { createRequire } from "node:module"; import { gateway, connect, sleep, OC } from "./lib.mjs";
const { WebSocketServer } = createRequire(OC)("ws"); const FP = 18990, PRIVATE = "fixture-private-route"; let current;
const cases = [
  { name: "known identifiers, before ready", phase: "connect", error: { type: "invalid_request_error", code: "model_not_found" }, want: "type=invalid_request_error, code=model_not_found" },
  { name: "known identifiers, in the session", phase: "stream", error: { type: "service_unavailable_error", code: "usage_check_failed" }, want: "type=service_unavailable_error, code=usage_check_failed" },
  { name: "private name in code, before ready", phase: "connect", error: { type: "invalid_request_error", code: PRIVATE }, want: "type=invalid_request_error, code=unrecognized" },
  { name: "private name in type and code, in the session", phase: "stream", error: { type: PRIVATE, code: PRIVATE }, want: "type=unrecognized, code=unrecognized" } ];
const server = new WebSocketServer({ host: "127.0.0.1", port: FP });
server.on("connection", (s) => { const send = (e) => s.send(JSON.stringify(e)); send({ type: "session.created", session: { id: "sess_fixture" } });
  const fail = () => { send({ type: "error", event_id: "event_fixture", error: { ...current.error, message: `${PRIVATE} fixture transcript text` } }); setTimeout(() => s.close(1000), 150); };
  s.on("message", (raw) => { const e = JSON.parse(String(raw)); if (e.type !== "session.update") return; if (current.phase === "connect") return fail(); send({ type: "session.updated", session: e.session ?? {} }); setTimeout(fail, 400); }); });
const gw = gateway("private", 18832, { talk: { realtime: { provider: "openai", mode: "realtime", transport: "gateway-relay", brain: "agent-consult", model: "gpt-realtime-2.1", providers: { openai: { apiKey: "fixture-key", baseUrl: `ws://127.0.0.1:${FP}/v1/realtime` } } } } });
await gw.waitReady(); let bad = 0;
for (current of cases) {
  const mark = gw.text().length, seen = []; console.log(`--- ${current.name}: provider sends ${JSON.stringify(current.error)}`);
  const c = await connect(18832, { scopes: ["operator.read", "operator.talk"], onEvent: (f) => { if (f.event === "talk.event" && f.payload.type === "error") seen.push(f.payload); } });
  const r = await c.request("talk.session.create", { mode: "realtime", transport: "gateway-relay", brain: "agent-consult" }); if (!r.ok) console.log("  create failed:", JSON.stringify(r.error));
  await sleep(4000); c.close();
  const lines = gw.text().slice(mark).split("\n").filter((l) => l.includes("talk relay: realtime provider failed"));
  console.log(`  client: ${seen.length} error event(s) ${JSON.stringify(seen.map(({ code, message, phase }) => ({ code, message, phase })))}`);
  console.log(lines.map((l) => "  Gateway log: " + l.replace(/^[0-9T:.+-]+ /, "")).join("\n") || "  Gateway log: (no line)");
  const ok = lines.length > 0 && lines[0].includes(`phase=${current.phase}`) && lines.every((l) => l.includes(current.want)) && seen.length > 0 && !JSON.stringify(seen).includes(PRIVATE); if (!ok) bad++; console.log(`  as wanted: ${ok}`);
}
const n = (gw.text().match(new RegExp(`${PRIVATE}|fixture transcript text`, "g")) ?? []).length; console.log(`== private text in the whole Gateway log: ${n} time(s); cases not as wanted: ${bad}`);
gw.stop(); await sleep(1500); process.exit(bad || n ? 1 : 0);
