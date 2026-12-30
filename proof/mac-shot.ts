// openclaw#235947: the staged macOS driver, started with the app's own arguments, and the plugin's own macOS client asking it for screenshots.
// The parent is this process, not OpenClaw.app, so macOS applies the screen recording permission of the CI shell.
import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync, existsSync } from "node:fs";
import { createCuaMcpDriver } from "./src/mcp-driver-client.js";
const binary = process.argv[2]; const socket = `${mkdtempSync("/tmp/cua-")}/d.sock`; const bundle = "ai.openclaw.mac";
const env = { ...process.env, CUA_DRIVER_EMBEDDED: "1", CUA_DRIVER_HOST_BUNDLE_ID: bundle, CUA_DRIVER_PERMISSION_MODE: "unrestricted", CUA_DRIVER_DANGEROUSLY_BYPASS_APPROVALS: "1", CUA_DRIVER_RS_TELEMETRY_ENABLED: "false", CUA_DRIVER_RS_UPDATE_CHECK: "false", CUA_DRIVER_EMBEDDED_HOST_PID: String(process.pid) };
const daemon = spawn(binary, ["serve", "--embedded", "--parent-liveness-stdio", "--no-permissions-gate", "--socket", socket, "--host-bundle-id", bundle, "--permission-mode", "unrestricted", "--dangerously-bypass-approvals"], { env, stdio: ["pipe", "ignore", "pipe"] });
let err = ""; daemon.stderr.on("data", (d) => (err += d)); for (let i = 0; i < 100 && !existsSync(socket); i++) await new Promise((r) => setTimeout(r, 100));
console.log(`${process.platform}-${process.arch}, ${execFileSync(binary, ["--version"]).toString().trim()}, socket ready: ${existsSync(socket)}`);
const s = createCuaMcpDriver({ binaryPath: binary, socketPath: socket }); let ok = 0; const total = 25;
try { for (let i = 0; i < total; i++) { const r = await s.getDesktopState(); if (r.isError) throw new Error(`call ${i + 1}: ${r.errorCode ?? ""} ${r.text}`); const img = r.images.find((x) => x.mimeType === "image/png"); const png = Buffer.from(img?.dataBase64 ?? "", "base64"); if (png.length > 1000) ok++;
  if (i === 0) { writeFileSync("/tmp/mac-shot.png", png); const d = r.structuredContent as Record<string, unknown>; console.log(`first screenshot: ${png.length} bytes, ${png.readUInt32BE(16)}x${png.readUInt32BE(20)}, screen ${d.screen_width}x${d.screen_height}, scale ${d.scale_factor}`); } } } catch (e) { console.log("ERROR", String(e).slice(0, 600)); }
console.log(`screenshots: ${ok} of ${total}`); if (ok !== total) console.log("driver stderr:\n" + err.slice(-1500)); daemon.kill("SIGTERM"); process.exit(ok === total ? 0 : 1);
