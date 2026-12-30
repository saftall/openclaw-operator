// Runs frontmostState() exactly as it stands in the given version of the live proof script.
import { readFileSync, writeFileSync, mkdtempSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import path from "node:path";
const [label, file, want] = process.argv.slice(2);
const source = readFileSync(file, "utf8");
const start = source.indexOf("type FrontmostState =");
const end = source.indexOf("function isTargetFrontmost(");
if (start < 0 || end < start) throw new Error("frontmostState was not found in the script");
const run = path.join(mkdtempSync(path.join(tmpdir(), "front-")), "run.ts");
writeFileSync(run, `import { execFile } from "node:child_process";\nimport { promisify } from "node:util";\nconst execFileAsync = promisify(execFile);\n${source.slice(start, end)}\nconsole.log(JSON.stringify(await frontmostState()));\n`);
let out;
try {
  out = execFileSync(process.execPath, [run], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
} catch (error) {
  out = String(error.stderr).split("\n").find((line) => line.startsWith("Error:")) ?? String(error);
}
const ok = out === JSON.stringify({ kind: "application", name: want });
console.log(`${label}: ${ok ? "reads the name" : "FAILS"} | ${out}`);
process.exit(ok ? 0 : 1);
