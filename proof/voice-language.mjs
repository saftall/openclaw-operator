// openclaw#164965: the published @openclaw/voice-call build. Feeds the providers exactly the fields the
// classic manager passes (extensions/voice-call/src/manager/outbound.ts playTts/startListening, manager/events.ts
// playMessageAndHangup) and prints the language each carrier request carries. Carrier HTTP is captured, never sent.
import { readdirSync } from "node:fs";
const dir = process.argv[2];
const pick = (p) => dir + "/" + readdirSync(dir).filter((f) => f.startsWith(p + "-") && f.endsWith(".mjs") || f.startsWith(p + "-") && f.endsWith(".js")).find((f) => !f.includes("region"));
const { TwilioProvider } = await import(pick("twilio"));
const { TelnyxProvider } = await import(pick("telnyx"));
const { PlivoProvider } = await import(pick("plivo"));
const langs = (s) => [...String(s).matchAll(/<(Say|Gather|Speak|GetInput)\b[^>]*>/g)].map((m) => {
  const l = m[0].match(/language="([^"]*)"/); return `<${m[1]}> language=${l ? l[1] : "(none)"}`; }).join(", ");
const wh = "https://example.invalid/voice/webhook";
// Twilio
const tw = new TwilioProvider({ accountSid: "AC" + "0".repeat(32), authToken: "probe" }, { publicUrl: wh });
const twSent = []; tw.apiRequest = async (path, params) => { twSent.push(params); return {}; };
tw.callWebhookUrls.set("CA1", wh);
await tw.playTts({ callId: "c1", providerCallId: "CA1", text: "Hallo", voice: undefined, tts: undefined, listenAfterPlayback: true, turnToken: "t1" });
await tw.startListening({ callId: "c1", providerCallId: "CA1", turnToken: "t1" });
await tw.playMessageAndHangup({ callId: "c1", providerCallId: "CA1", text: "Tschuess" });
await tw.playTts({ callId: "c1", providerCallId: "CA1", text: "Hallo", locale: "de-DE", listenAfterPlayback: true, turnToken: "t2" });
await tw.startListening({ callId: "c1", providerCallId: "CA1", language: "de-DE", turnToken: "t2" });
const tl = (i) => langs(twSent[i]?.Twiml);
console.log("Twilio playTts (manager fields):          ", tl(0));
console.log("Twilio startListening (manager fields):   ", tl(1));
console.log("Twilio playMessageAndHangup (manager):    ", tl(2));
console.log("Twilio playTts with locale de-DE (control):", tl(3));
console.log("Twilio startListening language de-DE (ctl):", tl(4));
// Telnyx
const tx = new TelnyxProvider({ apiKey: "probe", connectionId: "probe" }, {});
const txSent = []; tx.api = { request: async (path, body) => { txSent.push([path.replace(/calls\/[^/]+/, "calls/<id>"), body]); return {}; } };
await tx.playTts({ callId: "c1", providerCallId: "v3:probe", text: "Hallo", voice: undefined });
await tx.startListening({ callId: "c1", providerCallId: "v3:probe" });
await tx.playTts({ callId: "c1", providerCallId: "v3:probe", text: "Hallo", locale: "de-DE" });
await tx.startListening({ callId: "c1", providerCallId: "v3:probe", language: "de" });
txSent.forEach(([p, b], i) => console.log(`Telnyx ${i < 2 ? "(manager fields)" : "(control)       "} ${p}: language=${b.language}`));
// Plivo: the manager's startListening/playTts store {language: input.language}/{locale: input.locale}; the XML is built
// by these static helpers when Plivo fetches the next leg. Manager fields leave both undefined.
console.log("Plivo GetInput (language undefined):     ", langs(PlivoProvider.xmlGetInputSpeech({ text: undefined, language: undefined, actionUrl: wh })));
console.log("Plivo GetInput (language de-DE, control): ", langs(PlivoProvider.xmlGetInputSpeech({ text: undefined, language: "de-DE", actionUrl: wh })));
const voice = (i) => String(twSent[i]?.Twiml).match(/<Say[^>]*voice="([^"]*)"/)?.[1] ?? "(none)";
console.log("Twilio <Say> voice, manager fields / locale de-DE / message and hang up:", voice(0), "/", voice(3), "/", voice(2));
console.log("Telnyx transcription_start body fields:", Object.keys(txSent[1][1]).join(", "));
console.log("Telnyx speak body fields:", Object.keys(txSent[0][1]).join(", "), `(voice=${txSent[0][1].voice})`);
