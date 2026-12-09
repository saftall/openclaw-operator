#!/usr/bin/env bash
# Fork-only observer for the persistent Chromium e2e spec on a throwaway kind
# cluster. Records every change of the instance pod's container states, plus
# the chromium and init-chromium-data-owner logs of each pod, until
# /tmp/obs-stop exists.
set -u
out="$1"
nspat="${2:-test-omit-fsgroup-chromium-}"
stopfile="${4:-/tmp/obs-stop}"
pod="${3:-omit-fsgroup-chromium-0}"
prev=""
start=$(date +%s)
declare -A seen_prev

# keep FILE CMD...: replace FILE with CMD's output only when CMD succeeds
# with some output, so a pod or namespace that is going away does not
# overwrite what was captured before.
keep() {
  local f="$1"
  shift
  if "$@" > "$f.tmp" 2>/dev/null && [ -s "$f.tmp" ]; then mv "$f.tmp" "$f"; else rm -f "$f.tmp"; fi
}

while [ ! -f "$stopfile" ]; do
  ns=$(kubectl get ns -o name 2>/dev/null | grep "$nspat" | tail -1 | cut -d/ -f2)
  if [ -n "$ns" ]; then
    json=$(kubectl -n "$ns" get pod "$pod" -o json 2>/dev/null || true)
    if [ -n "$json" ]; then
      line=$(jq -r '
        def st: (.state | keys[0]) + (if .state.terminated then "(\(.state.terminated.exitCode))" else "" end)
          + (if .state.waiting then "(\(.state.waiting.reason))" else "" end);
        def last: if .lastState.terminated then " last=\(.lastState.terminated.exitCode)/\(.lastState.terminated.reason)" else "" end;
        [ "pod=" + .metadata.uid[0:8], .status.phase,
          ([.status.initContainerStatuses[]? | "\(.name)[\(st) ready=\(.ready) restarts=\(.restartCount)\(last)]"] | join(" ")),
          ([.status.containerStatuses[]? | "\(.name)[\(st) ready=\(.ready)]"] | join(" "))
        ] | join(" | ")' <<<"$json")
      if [ "$line" != "$prev" ]; then
        echo "+$(( $(date +%s) - start ))s $line" >> "$out/pod.log"
        prev="$line"
      fi
      uid=$(jq -r '.metadata.uid[0:8]' <<<"$json")
      keep "$out/chromium-$uid.log" kubectl -n "$ns" logs "$pod" -c chromium --tail=300
      keep "$out/init-chromium-data-owner-$uid.log" kubectl -n "$ns" logs "$pod" -c init-chromium-data-owner
      restarts=$(jq -r '[.status.initContainerStatuses[]? | select(.name == "chromium") | .restartCount][0] // 0' <<<"$json")
      if [ "$restarts" != 0 ] && [ -z "${seen_prev[$uid-$restarts]:-}" ]; then
        keep "$out/chromium-$uid-previous-$restarts.log" kubectl -n "$ns" logs "$pod" -c chromium --previous --tail=300
        seen_prev[$uid-$restarts]=1
      fi
      keep "$out/events.txt" kubectl -n "$ns" get events --sort-by=.lastTimestamp
    fi
  fi
  sleep 3
done
