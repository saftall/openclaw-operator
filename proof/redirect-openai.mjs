// Node preload for the Gateway process only: TLS connections to api.openai.com and chatgpt.com go to the local stand-in.
// GPT-Live has a fixed endpoint and refuses a custom baseUrl, so a setting cannot do this. OpenClaw is untouched.
import tls from "node:tls";
import { syncBuiltinESMExports } from "node:module";
const TARGETS = ["api.openai.com", "chatgpt.com"];
const PORT = Number(process.env.FIXTURE_PORT ?? 8443);
const original = tls.connect;
tls.connect = function patchedConnect(...args) {
  const options = args.find((a) => a && typeof a === "object" && !Array.isArray(a));
  const target = options && TARGETS.find((t) => [options.servername, options.host, options.hostname].includes(t));
  if (target) {
    options.servername = target;
    options.host = "127.0.0.1";
    options.port = PORT;
    for (const key of ["lookup", "socket", "path"]) delete options[key];
  }
  return original.apply(this, args);
};
syncBuiltinESMExports();
