#!/bin/bash
# Runs in the openclaw checkout on a throwaway CI Mac: the packaged app, its bundled CUA driver, and permissions that belong to the app alone.
set -uo pipefail
R="$PWD"; EV="$1"; APP="$R/dist/OpenClaw.app"; W="$HOME/rig"; OUT="$HOME/out"; P=cuaproof; PORT=19555; RIG="$R/scripts/dev/computer-use-macos-live-rig.sh"
TCC="/Library/Application Support/com.apple.TCC/TCC.db"; mkdir -p "$OUT"; say() { printf '\n=== %s\n' "$*"; }
export OPENCLAW_NO_AUTO_UPDATE=1 DO_NOT_TRACK=1; ROUNDS="${ROUNDS:-3}"
BID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
say "The packaged app"; sw_vers; uname -m; csrutil status
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' -c 'Print :OpenClawGitCommit' "$APP/Contents/Info.plist"; echo "bundle id: $BID"
DRV="$(find "$APP" -type f -name 'cua-driver*' -perm +111 | head -1)"; echo "bundled driver: ${DRV#"$APP"/}"; "$DRV" --version; codesign -dv "$APP" 2>&1 | grep -E "Identifier|Signature|TeamId"
tcc() { sudo sqlite3 "$TCC" "$1"; }
say "Permissions of the app before"; tcc "SELECT service, client, auth_value FROM access WHERE client LIKE '%openclaw%';"; echo "(end of list)"
openapp() { open -n --env OPENCLAW_PROFILE=$P --env OPENCLAW_NO_AUTO_UPDATE=1 --stdout "$OUT/app-$1.out" --stderr "$OUT/app-$1.err" "$APP"; }
stopapp() { pkill -f "$APP/Contents/MacOS/OpenClaw" ; sleep 5; pgrep -fl cua-driver || echo "no driver process left"; }
procs() { ps -axo pid,ppid,command | grep -E "OpenClaw.app/Contents|cua-driver" | grep -v grep | cut -c1-230; }
approve() { for _ in $(seq 1 "$1"); do
    "$RIG" nodes "$W" > "$W/nodes.json" 2> "$W/nodes.err"
    ID="$(node -e 'const t=require("fs").readFileSync(process.argv[1],"utf8");const j=JSON.parse(t.slice(t.indexOf("{")));const p=(j.pending??[])[0];console.log(p?(p.requestId??p.id??""):"")' "$W/nodes.json" 2>/dev/null)"
    [ -n "$ID" ] && { echo "approve node request"; "$RIG" approve "$W" "$ID" > "$W/approve.json" 2>&1; echo "approve exit $?"; }
    node -e 'const t=require("fs").readFileSync(process.argv[1],"utf8");const j=JSON.parse(t.slice(t.indexOf("{")));process.exit((j.paired??[]).some((n)=>n.connected||n.connectedAtMs)&&!(j.pending??[]).length?0:1)' "$W/nodes.json" 2>/dev/null && return 0
    sleep 5; done; echo "node list at the end:"; head -c 1500 "$W/nodes.json"; tail -5 "$W/nodes.err"; return 1; }
shot() { OPENCLAW_CONFIG_PATH="$W/gateway.json" OPENCLAW_STATE_DIR="$W/agent-state" node --import tsx scripts/dev/zz-app-shot.ts "$1" "$OUT/$2"; }
allow() { for n in 1 2 3; do echo "prompts, round $n:"; r="$(perl -e 'alarm 120; exec @ARGV' osascript "$EV/proof/allow.applescript" 2>&1)"; echo "$r" | cut -c1-200
    case "$r" in *"pressed: true"*) ;; *) [ "${1:-}" = coordinates ] && [ $n = 1 ] && perl -e 'alarm 30; exec @ARGV' osascript -e 'tell application "System Events" to click at {541, 431}' 2>&1 | cut -c1-200;; esac; sleep 4; screencapture -x "$OUT/prompt-$2-$n.png"
    case "$r" in *"pressed: true"*) ;; *) [ $n -gt 1 ] && return;; esac; done; }
say "Prepare upstream's live rig (scripts/dev/computer-use-macos-live-rig.sh)"; mkdir -p "$W"; "$RIG" prepare $P $PORT "$APP" "$W" cua || exit 1
cp "$EV/proof/app-shot.ts" scripts/dev/zz-app-shot.ts
nohup "$RIG" gateway "$W" > "$OUT/gateway.log" 2>&1 &
for _ in $(seq 1 90); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 2; done; curl -s -o /dev/null -w "gateway answers: %{http_code}\n" "http://127.0.0.1:$PORT/"
say "1. The app without permissions"; openapp 1; sleep 20; approve 24; procs; shot 1 none; A=$?
screencapture -x "$OUT/desktop-1.png"; stopapp
say "2. Grant Accessibility and Screen Recording to the app itself (nobody can click on this machine, so the grant is written to its permission database)"
codesign -d -r- "$APP" 2>/dev/null | sed -n 's/^#* *designated => //p' > "$W/req.txt"; cat "$W/req.txt"; csreq -r "$W/req.txt" -b "$W/req.bin" || csreq -r- -b "$W/req.bin" < "$W/req.txt"; HEX="$(xxd -p "$W/req.bin" | tr -d '\n')"; echo "requirement: ${#HEX} hex digits"
for S in kTCCServiceAccessibility kTCCServiceScreenCapture; do tcc "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, csreq, indirect_object_identifier_type, indirect_object_identifier, flags, last_modified) VALUES ('$S', '$BID', 0, 2, 4, 1, X'$HEX', 0, 'UNUSED', 0, CAST(strftime('%s','now') AS INTEGER));"; done
sudo pkill -x tccd; sleep 3; tcc "SELECT service, client, auth_value FROM access WHERE client LIKE '%openclaw%';"
for C in /bin/bash /usr/bin/osascript; do tcc "INSERT OR IGNORE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, indirect_object_identifier_type, indirect_object_identifier, flags, last_modified) VALUES ('kTCCServiceAccessibility', '$C', 1, 2, 4, 1, 0, 'UNUSED', 0, CAST(strftime('%s','now') AS INTEGER));"; done
# One caller owns the computer until it closes its session, and this test's caller cannot close it. So every round starts the app again.
round() { # round <app run> <calls> <file> ; on a failure: what is on the screen, and where the driver and macOS's capture service wait
  openapp "$1"; sleep 15; approve 24; shot "$2" "$3"; local r=$?
  if [ $r != 0 ]; then screencapture -x "$OUT/hang-$3.png"; for N in cua-driver replayd; do for I in $(pgrep "$N"); do sudo sample "$I" 3 -file "$OUT/sample-$3-$N-$I.txt" > /dev/null 2>&1; done; done; ls "$OUT" | grep "sample-$3" ; fi
  stopapp; return $r; }
T0="$(date '+%Y-%m-%d %H:%M:%S')"; U=0; B=0
say "3. The app with its own permissions, while nobody answers the prompt macOS shows on top of them: $ROUNDS round(s)"
for K in $(seq 1 "$ROUNDS"); do round "u$K" 60 "unanswered-$K" || U=$((U+1)); done; screencapture -x "$OUT/desktop-2.png"
say "4. Allow is pressed in that prompt after the first screenshot: $ROUNDS round(s)"
allow > "$OUT/allow-0.txt" none before 2>&1; cat "$OUT/allow-0.txt"; export -f allow; export EV OUT
for K in $(seq 1 "$ROUNDS"); do AFTER_FIRST="allow none round$K" round "a$K" 60 "allowed-$K" || B=$((B+1)); done
say "Who asked macOS for the permission"; sudo log show --start "$T0" --style compact --predicate 'subsystem == "com.apple.TCC"' 2>/dev/null | grep -E "kTCCServiceScreenCapture|kTCCServiceAccessibility|AttributionChain" | grep -iE "openclaw|cua" | sed -E 's/^.{0,60}tccd/tccd/' | cut -c1-420 | sort | uniq -c | sort -rn | head -12
say "5. Upstream's own live proof with a TextEdit window in the background"; printf 'BEFORE' > /tmp/cua-target.txt; open -a TextEdit /tmp/cua-target.txt; sleep 6; openapp proof; sleep 15; approve 24; open -a TextEdit; sleep 2; open -a Calculator; sleep 4
echo "-- what macOS $(sw_vers -productVersion) prints for the front application"; ASN="$(lsappinfo front)"; echo "front: $ASN"; for K in name LSDisplayName displayname; do echo "[info -only $K]"; lsappinfo info -only "$K" "$ASN"; done
echo "-- the proof script as it is"; "$RIG" proof "$W" cua cua-target "typed through the bundled CUA driver" > "$OUT/proof-asis.json" 2> "$OUT/proof-asis.err"; echo "exit $?"; grep -m1 -E "Error" "$OUT/proof-asis.err" | cut -c1-200
stopapp; printf 'BEFORE' > /tmp/cua-target.txt; pkill -x TextEdit; sleep 2; open -a TextEdit /tmp/cua-target.txt; sleep 4; openapp proof2; sleep 15; approve 24; open -a Calculator; sleep 4
echo "-- the same script, reading both ways macOS prints the name"
perl -0pi -e 's{(/"LSDisplayName"="\(\[\^"\]\*\)"/u\.exec\(stdout\)\?\.\[1\]);}{$1 ?? /^"([^"]*)" ASN:/u.exec(stdout.trim())?.[1];}' scripts/dev/computer-use-macos-live-proof.ts; git diff -U0 -- scripts/dev/computer-use-macos-live-proof.ts | tail -3
"$RIG" proof "$W" cua cua-target "typed through the bundled CUA driver" > "$OUT/proof.json" 2> "$OUT/proof.err"; C=$?; node -e 'try{const j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(JSON.stringify({provider:j.provider,screenshot:String(j.screenshot).slice(0,200),target:{app:j.target.appName,title:j.target.title},frontmost:j.frontmost,values:j.values,results:j.results,assertions:j.assertions},null,1))}catch(e){console.log("no result:",e.message)}' "$OUT/proof.json"; tail -c 900 "$OUT/proof.err"
screencapture -x "$OUT/desktop-3.png"; cp "$W"/window-* "$OUT"/ 2>/dev/null; stopapp; pkill -f "gateway run"
grep -iE "cua|computer" "$OUT/gateway.log" | cut -c1-240 | tail -15
echo; echo "== driver $("$DRV" --version): without permissions exit $A (wanted: not 0); rounds with a failure while the prompt is unanswered: $U of $ROUNDS; rounds with a failure after Allow: $B of $ROUNDS; upstream's live proof: exit $C"; [ $A != 0 ] && [ $U = 0 ] && [ $B = 0 ] && [ $C = 0 ]
