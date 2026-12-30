// openclaw#223804: a paired node host answers screen.snapshot again and again. Counts the native handles in the process that holds the driver.
import { readFileSync } from "node:fs"; import { dirname, join } from "node:path"; import { setup, driverOf, OC, sleep } from "./node-lib.mjs";
console.log(`${process.platform}-${process.arch}, Node ${process.version}, openclaw ${JSON.parse(readFileSync(join(dirname(OC), "package.json"))).version} installed from its npm package, @trycua/cua-driver ${driverOf(OC)}`);
const t = await setup(); const doc = await t.gw.cli(["doctor", "--lint", "--only", "cua-computer/driver-artifacts"]); console.log("doctor cua-computer/driver-artifacts:", (doc.stdout + doc.stderr).trim().split("\n").slice(-3).join(" / ").slice(0, 330));
const me = await t.run(OC); console.log(`node connected: platform ${me.platform}; computer commands: ${me.commands.filter((x) => /screen|computer/.test(x)).join(", ")}`);
const shot = async (n) => { const r = await t.snapshot(); if (!r.ok) t.fail(`screen.snapshot ${n}: ${JSON.stringify(r.error).slice(0, 600)}`); return r.image; };
const first = await shot(1); console.log(`first screen.snapshot: ok, ${first.format} ${first.width}x${first.height}, ${Math.round((first.base64 ?? first.data ?? "").length * 0.75 / 1024)} KB`);
console.log(`| screen.snapshot calls | libuv async handles in the node host | ${process.platform === "win32" ? "Windows handles of the process" : "open file descriptors"} | RSS (MB) |\n|---|---|---|---|`); let done = 1, ok = 1, start, last;
for (const target of [1, 51, 101, 201, 401]) { while (done < target) { await shot(++done); ok++; } last = await t.count(); start ??= last; console.log(`| ${done} | ${last.async} | ${t.osHandles(last.pid)} | ${last.rss} |`); }
console.log(`successful calls: ${ok} of ${done}; process: ${last.cmd}; same process for all calls: ${start.pid === last.pid}; growth ${last.async - start.async}`); await t.end(); process.exit(0);
