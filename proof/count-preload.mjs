// Loaded with NODE_OPTIONS=--import into the node host. On request it writes Node's own diagnostic report numbers to a file. Works on Windows too, where the report signal does not exist.
import { isMainThread } from "node:worker_threads"; import { readdirSync, writeFileSync, renameSync } from "node:fs"; import { basename, join } from "node:path";
const dir = new URL(import.meta.url).searchParams.get("dir");
if (isMainThread && dir) { const done = new Set(); process.report.excludeNetwork = true; setInterval(() => { let files; try { files = readdirSync(dir); } catch { return; }
  for (const f of files) { if (!f.endsWith(".ask") || done.has(f)) continue; done.add(f); writeFileSync(join(dir, `${f}.${process.pid}.begin`), ""); const r = process.report.getReport(); const n = (x) => (x.libuv ?? []).filter((h) => h.type === "async").length;
    const out = { pid: process.pid, async: n(r) + (r.workers ?? []).reduce((s, w) => s + n(w), 0), driver: r.sharedObjects.some((s) => /cua_driver_node_runtime/.test(s)), rss: Math.round(process.memoryUsage().rss / 1048576), cmd: process.argv.slice(1, 4).map((a) => basename(a)).join(" ") };
    const to = join(dir, `${f}.${process.pid}.json`); writeFileSync(to + ".tmp", JSON.stringify(out)); renameSync(to + ".tmp", to); } }, 200).unref(); }
