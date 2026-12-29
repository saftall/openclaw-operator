// Pins one @trycua/cua-driver version in an openclaw checkout: both package.json pins and, with --digests, the native file digests the plugin verifies.
import { readFileSync, writeFileSync, mkdtempSync } from "node:fs"; import { execFileSync } from "node:child_process"; import { createHash } from "node:crypto";
const [v, digests] = process.argv.slice(2);
for (const f of ["package.json", "extensions/cua-computer/package.json"]) { const s = readFileSync(f, "utf8"); const t = s.replace(/("@trycua\/cua-driver": ")[^"]+(")/, `$1${v}$2`); if (s === t && !s.includes(`"@trycua/cua-driver": "${v}"`)) throw new Error(`no pin in ${f}`); writeFileSync(f, t); }
if (digests === "--digests") { const f = "extensions/cua-computer/package.json"; const j = JSON.parse(readFileSync(f, "utf8"));
  for (const [plat, rec] of Object.entries(j.cuaDriverArtifacts)) { if (!rec.files) continue; const d = mkdtempSync("/tmp/cua-"); execFileSync("npm", ["pack", `@trycua/cua-driver-${plat}@${v}`, "--loglevel=error", "--pack-destination", d]); execFileSync("bash", ["-c", `tar -xzf ${d}/*.tgz -C ${d}`]);
    for (const name of Object.keys(rec.files)) { const now = createHash("sha256").update(readFileSync(`${d}/package/${name}`)).digest("hex"); console.log(`${plat}/${name}: ${rec.files[name].slice(0, 12)} -> ${now.slice(0, 12)}`); rec.files[name] = now; } }
  writeFileSync(f, JSON.stringify(j, null, 2) + "\n"); }
