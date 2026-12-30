// openclaw#210145: which warning the Gateway writes for one realtime failure, and how often. Real Gateway, real talk.session.create, local stand-ins.
import { createRequire } from "node:module"; import { createServer } from "node:https"; import { readFileSync } from "node:fs"; import { execFileSync } from "node:child_process"; import { dirname } from "node:path"; import { fileURLToPath } from "node:url";
import { gateway, connect, sleep, OC } from "./lib.mjs";
const { WebSocketServer } = createRequire(OC)("ws"); const here = dirname(fileURLToPath(import.meta.url)); const PRIVATE = "fixture-private-route"; let current, bad = 0, leaks = 0;
const fixtureError = (type, code) => ({ type: "error", event_id: "event_fixture", error: { ...(type ? { type } : {}), ...(code ? { code } : {}), message: `${PRIVATE}: fixture transcript text` } });
const talk = (provider, model, config) => ({ mode: "realtime", transport: "gateway-relay", brain: "agent-consult", provider, model, providers: { [provider]: config } });
async function run(name, port, extra, env, cases) {
  const gw = gateway(name, port, extra, env); await gw.waitReady();
  for (current of cases) {
    const mark = gw.text().length, seen = [];
    const c = await connect(port, { scopes: ["operator.read", "operator.talk"], onEvent: (f) => { if (f.event === "talk.event" && f.payload.type === "error") seen.push(f.payload.message); } });
    const r = await c.request("talk.session.create", { mode: "realtime", transport: "gateway-relay", brain: "agent-consult" }); if (current.speak) for (let i = 0; i < 60 && !/talk relay: realtime \w+ failed/.test(gw.text().slice(mark)); i++) await sleep(1000);
    await sleep(3000); c.close();
    const lines = gw.text().slice(mark).split("\n").filter((l) => /talk relay: realtime \w+ failed/.test(l)).map((l) => l.replace(/^.*?talk relay: realtime /, ""));
    const general = (gw.text().slice(mark).match(/OpenAI GPT-Live provider error/g) ?? []).length; const ok = JSON.stringify(lines) === JSON.stringify(current.want) && general === 0; if (!ok) bad++;
    console.log(`--- ${name}: ${current.name}\n  client: ${r.ok ? `session created, ${seen.length} error event(s)` : `create refused: ${r.error.message}`}${seen.length ? ` "${[...new Set(seen)].join('", "')}"` : ""}\n  Gateway warnings: ${lines.length}${lines.map((l) => `\n    ${l}`).join("")}\n  older general lines ("OpenAI GPT-Live provider error"): ${general}\n  as wanted: ${ok}`); if (current.show || !ok) console.log(gw.text().slice(mark).split("\n").map((l) => "    | " + l.slice(0, 220)).join("\n"));
    if (JSON.stringify([r.error ?? null, seen]).includes(PRIVATE)) leaks++;
  }
  leaks += (gw.text().match(/fixture-private-route|fixture transcript text|proof-fake-realtime-key/g) ?? []).length; gw.stop(); await sleep(1500);
}
// 1. GPT Realtime: more than 1 MiB before the session is ready. The transport rejects connect() and calls onError with the same Error.
const FP = 18990; const ws = new WebSocketServer({ host: "127.0.0.1", port: FP });
ws.on("connection", (s) => { s.send(JSON.stringify({ type: "session.created", session: { id: "sess_fixture" } })); s.on("message", (raw) => { if (JSON.parse(String(raw)).type !== "session.update") return; for (let i = 0; i < 3; i++) s.send(JSON.stringify({ type: "fixture.padding", pad: "x".repeat(400_000) })); }); });
await run("GPT Realtime", 18841, { talk: { realtime: talk("openai", "gpt-realtime-2.1", { apiKey: "proof-fake-realtime-key", baseUrl: `ws://127.0.0.1:${FP}/v1/realtime` }) } }, {}, [
  { name: "startup limit exceeded before ready", want: ["session failed (provider=openai, phase=connect, category=unclassified)"] }]);
// 2. A provider plugin that throws in createBridge.
await run("third-party plugin", 18842, { plugins: { load: { paths: [`${here}/voice-plugin`] }, entries: { "proof-voice": { enabled: true } } }, talk: { realtime: talk("proof-voice", "proof-model", {}) } }, {}, [
  { name: "createBridge throws", want: ["provider failed (provider=proof-voice, phase=connect, category=unclassified, type=invalid_request_error, code=unrecognized)"] }]);
// 3. GPT-Live. Its address is fixed, so a preload in the Gateway process sends TLS for api.openai.com to this stand-in.
execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "/tmp/k.pem", "-out", "/tmp/c.pem", "-days", "2", "-subj", "/CN=api.openai.com", "-addext", "subjectAltName=DNS:api.openai.com"], { stdio: "ignore" });
const https = createServer({ cert: readFileSync("/tmp/c.pem"), key: readFileSync("/tmp/k.pem") }); const live = new WebSocketServer({ server: https });
live.on("connection", (s) => { let begun = false; s.on("message", (raw) => { const e = JSON.parse(String(raw)); if (e.type === "session.close") { s.send(JSON.stringify({ type: "session.closed", reason: "close_requested" })); return s.close(1000); } if (begun) return; begun = true;
  const fail = () => s.send(JSON.stringify(fixtureError(...current.error))); if (current.before) return fail();
  s.send(JSON.stringify({ type: "session.started", session: { id: "sess_fixture", expires_at: Math.floor(Date.now() / 1000) + 1800 } })); if (!current.speak) return setTimeout(fail, 600);
  current.speak.forEach((text, i) => setTimeout(() => { s.send(JSON.stringify({ type: "session.input_transcript.delta", delta: text, start_ms: i * 15000, end_ms: i * 15000 + 900 })); s.send(JSON.stringify({ type: "session.delegation.created", delegation: { id: `delegation_${i}`, type: "delegation", target: "client" }, offset_ms: i * 15000 + 1000 })); }, 600 + i * 15000)); }); });
await new Promise((r) => https.listen(8443, "127.0.0.1", r));
const gptLive = (phase, category, rest) => [`provider failed (provider=openai, phase=${phase}, category=${category}${rest ? `, ${rest}` : ""})`];
await run("GPT-Live", 18843, { talk: { realtime: talk("openai", "gpt-live-1", { apiKey: "proof-fake-realtime-key" }) } }, { NODE_EXTRA_CA_CERTS: "/tmp/c.pem", NODE_OPTIONS: `--import=${here}/redirect-openai.mjs`, FIXTURE_PORT: "8443" }, [
  { name: "known identifiers before the session starts", before: true, error: ["invalid_request_error", "model_not_found"], want: gptLive("connect", "unclassified", "type=invalid_request_error, code=model_not_found") },
  { name: "known identifiers on a running session", error: ["service_unavailable_error", "usage_check_failed"], want: gptLive("stream", "unclassified", "type=service_unavailable_error, code=usage_check_failed") },
  { name: "private name in type and code on a running session", error: [PRIVATE, PRIVATE], want: gptLive("stream", "unclassified", "type=unrecognized, code=unrecognized") },
  { name: "no type and no code on a running session", error: [], want: gptLive("stream", "unclassified", "") },
  { name: "a rejected key ends a running session", error: ["invalid_request_error", "invalid_api_key"], want: gptLive("stream", "unclassified", "type=invalid_request_error, code=invalid_api_key") }]);
// 4. GPT-Live again, now the provider reports nothing: the agent runs on a command line backend and cannot be steered when the person speaks a second time.
await run("GPT-Live, command line agent", 18844, { agents: { defaults: { model: "proof-cli/proof-model" } }, plugins: { load: { paths: [`${here}/cli-plugin`] }, entries: { "proof-cli": { enabled: true } } }, talk: { realtime: talk("openai", "gpt-live-1", { apiKey: "proof-fake-realtime-key" }) } }, { NODE_EXTRA_CA_CERTS: "/tmp/c.pem", NODE_OPTIONS: `--import=${here}/redirect-openai.mjs`, FIXTURE_PORT: "8443" }, [
  { name: "OpenClaw cannot steer its own run", speak: ["Read the notes from Monday. ", "Which city hosts the meeting? "], want: ["session failed (provider=openai, phase=stream, category=unclassified)"], show: true }]);
console.log(`== private text or key in the Gateway logs and client messages: ${leaks} time(s); cases not as wanted: ${bad}`); process.exit(bad || leaks ? 1 : 0);
