#!/bin/bash
# Runs the steps of contributing/nodes/computer-use-live-proof.md, "Linux X11 through Crabbox", on this runner.
set -uo pipefail
src=$1; rig=$src/scripts/dev/computer-use-macos-live-rig.sh; out=/tmp/rig-out; mkdir -p $out; cd "$src"
unset INVOCATION_ID SYSTEMD_EXEC_PID JOURNAL_STREAM NOTIFY_SOCKET
export XDG_SESSION_TYPE=x11 NO_AT_BRIDGE=0
openbox >/tmp/openbox.log 2>&1 &
s=$(mktemp -d /tmp/openclaw-cu-live.XXXXXX)
echo "$(git log --oneline -1); driver $(node -p "require('./extensions/cua-computer/node_modules/@trycua/cua-driver/package.json').version" 2>/dev/null)"
"$rig" prepare-linux cu-linux-live-proof 29431 "$s" >/tmp/rig-prepare.log 2>&1 || { cat /tmp/rig-prepare.log; exit 1; }; sed -n 1p /tmp/rig-prepare.log
"$rig" gateway "$s" >/tmp/rig-gateway.log 2>&1 & gw=$!
for i in $(seq 240); do curl -fs -m 1 http://127.0.0.1:29431/healthz >/dev/null && break; kill -0 $gw 2>/dev/null || { echo "gateway stopped"; tail -30 /tmp/rig-gateway.log; exit 1; }; sleep 1; done; echo "gateway up after ${i}s"
"$rig" node "$s" >/tmp/rig-node.log 2>&1 & nd=$!
"$rig" fixture "$s" "OpenClaw CUA X11 Target" "OpenClaw X11 Sentinel" "W3-LINUX BEFORE" >/tmp/rig-fixture.log 2>&1 & fx=$!
ok=""; for i in $(seq 40); do
  j=$("$rig" nodes "$s" 2>/dev/null); r=$(jq -r '.pending[0].requestId // empty' <<<"$j" 2>/dev/null)
  if [ -n "$r" ]; then "$rig" approve "$s" "$r" >/dev/null 2>&1 && echo "node commands approved"; fi
  jq -e '[.. | objects | select(.connected == true)] | length > 0' <<<"$j" >/dev/null 2>&1 && [ -z "$r" ] && [ "$i" -gt 2 ] && { ok=1; break; }; sleep 2; done
echo "node connected: ${ok:-no}"; grep "fixture ready" /tmp/rig-fixture.log || cat /tmp/rig-fixture.log
timeout 180 "$rig" proof "$s" cua "OpenClaw CUA X11 Target" "W3-LINUX CONFIRMED" >/tmp/rig-proof.log 2>&1; code=$?
echo "proof exit code $code"; tail -c 6000 /tmp/rig-proof.log
find "$s" -maxdepth 1 -name '*.png' -exec cp {} $out/ \;; find "$s" -maxdepth 1 -name '*result*.json' -exec cp {} $out/ \;; ls -l $out
[ $code = 0 ] || { echo "--- node log"; tail -40 /tmp/rig-node.log; echo "--- gateway log"; tail -30 /tmp/rig-gateway.log; }
kill $fx $nd $gw 2>/dev/null; exit $code
