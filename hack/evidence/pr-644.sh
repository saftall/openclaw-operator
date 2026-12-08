#!/usr/bin/env bash
# Evidence harness for stubbi/openclaw-operator#644 (OTel Collector as a native
# sidecar, with a regular-container fallback where native sidecars cannot run).
# Fork-only, not part of the PR.
#
# Commands (each writes evidence-out/report-<command>[-<arg>].md):
#   upgrade-128 direct    Kubernetes 1.28: install the previous release (chart
#                         and image), create a default instance, upgrade to
#                         this branch, create a second instance, then force
#                         --native-sidecars=true as a negative control.
#   upgrade-128 via-base  Same, but upgrade to the PR's merge base on main
#                         first, so the last step isolates this PR.
#   mixed                 1.29 control plane + 1.28 worker: auto detection, an
#                         instance on the 1.28 worker, then forced native
#                         sidecars on both nodes.
#   flush                 Pod deletion in pods rendered by this branch, native
#                         layout (auto) and regular layout (forced false): does
#                         the gateway's final OTLP batch reach the collector?
#
# Expects: a kind cluster named "evidence", images
# ghcr.io/evidence/openclaw-operator:branch (and :base for via-base, built from
# $BASE_DIR) loaded into it, helm, kubectl, jq, python3.
set -euo pipefail

CMD="${1:?command}"
ARG="${2:-}"
OC_TAG="${OC_TAG:-2026.12.3}"
PREV_CHART="${PREV_CHART:-0.40.0}"
BASE_DIR="${BASE_DIR:-/tmp/base}"
OUT="${OUT:-evidence-out}"
OP_NS=openclaw-operator-system
REL=openclaw-operator
NS=sidecar-evidence
IMG_REPO=ghcr.io/evidence/openclaw-operator
CP_NODE=evidence-control-plane
WORKER_NODE=evidence-worker
HERE="$(cd "$(dirname "$0")" && pwd)"
ANALYZE="$HERE/pr-644-analyze.py"
mkdir -p "$OUT"
REPORT="$OUT/report-${CMD}${ARG:+-$ARG}.md"
: >"$REPORT"
PLUGIN=default

log() { echo "[$(date -u +%H:%M:%SZ)] $*" >&2; }
rep() { echo "$*" >>"$REPORT"; }
now_ts() { date -u +%Y-%m-%dT%H:%M:%S.%NZ; }

# --- cluster and operator ------------------------------------------------------

cluster_info() {
  rep ""
  rep '```text'
  rep "API server: $(kubectl version -o json | jq -r .serverVersion.gitVersion)"
  rep "API server SidecarContainers gate: $(kubectl get --raw /metrics | grep '^kubernetes_feature_enabled{name="SidecarContainers"' || echo 'metric not found')"
  local n
  for n in $(kubectl get nodes -o name); do
    n="${n#node/}"
    rep "node $n: kubelet $(kubectl get node "$n" -o jsonpath='{.status.nodeInfo.kubeletVersion}'), SidecarContainers gate: $(kubectl get --raw "/api/v1/nodes/$n/proxy/metrics" | grep '^kubernetes_feature_enabled{name="SidecarContainers"' || echo 'metric not found')"
  done
  rep '```'
}

op_pod() { kubectl -n "$OP_NS" get pods --sort-by=.metadata.creationTimestamp -o name | tail -1; }

op_image() { kubectl -n "$OP_NS" get deploy -o jsonpath='{.items[0].spec.template.spec.containers[*].image}'; }

op_args() { kubectl -n "$OP_NS" get deploy -o json | jq -r '[.items[0].spec.template.spec.containers[].args[]?] | map(select(test("native-sidecars"))) | join(" ")'; }

# Wait until the newest operator pod holds the leader lease, then give it time
# to reconcile what exists.
op_wait_leader() {
  local pod deadline=$((SECONDS + 240))
  pod="$(op_pod)"
  until kubectl -n "$OP_NS" logs "$pod" --all-containers=true 2>/dev/null | grep -q -i "successfully acquired lease"; do
    if ((SECONDS >= deadline)); then
      log "no lease line in $pod"
      break
    fi
    sleep 3
  done
  log "operator $pod leads"
  sleep "${1:-20}"
}

decision() {
  local lines
  lines="$(kubectl -n "$OP_NS" logs "$(op_pod)" --all-containers=true 2>/dev/null |
    grep -E "native sidecar|kubelet does not support|cannot list nodes|no nodes found" | head -5 | cut -c1-400 || true)"
  rep ""
  rep "Operator \`$(op_image)\` $(op_args), startup log:"
  rep ""
  rep '```text'
  rep "${lines:-(no native sidecar lines: this operator build has no detection)}"
  rep '```'
}

helm_prev() {
  log "helm install chart $PREV_CHART"
  helm install "$REL" oci://ghcr.io/paperclipinc/charts/openclaw-operator --version "$PREV_CHART" \
    -n "$OP_NS" --create-namespace --wait --timeout 5m >/dev/null
}

helm_local() { # chart-dir image-tag [helm args]
  local chart="$1" tag="$2"
  shift 2
  log "helm upgrade --install $chart ($tag) $*"
  helm upgrade --install "$REL" "$chart" -n "$OP_NS" --create-namespace \
    --set image.repository="$IMG_REPO" --set image.tag="$tag" --set image.pullPolicy=IfNotPresent \
    "$@" --wait --timeout 5m >/dev/null
}

# --- instances -------------------------------------------------------------------

instance_header() {
  cat <<EOF
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawInstance
metadata:
  name: $1
  namespace: $NS
  annotations:
    openclaw.rocks/skip-backup: "true"
spec:
  image:
    repository: ghcr.io/openclaw/openclaw
    tag: "$OC_TAG"
EOF
}

frag_node() { # node [tolerate]
  printf '  availability:\n    nodeSelector:\n      kubernetes.io/hostname: %s\n' "$1"
  if [ "${2:-}" = tolerate ]; then
    printf '    tolerations:\n      - key: node-role.kubernetes.io/control-plane\n        operator: Exists\n        effect: NoSchedule\n'
  fi
}

frag_plugin() {
  [ "$PLUGIN" = enabled ] || return 0
  cat <<'EOF'
  config:
    raw:
      plugins:
        entries:
          diagnostics-otel:
            enabled: true
EOF
}

# A regular sidecar (spec.sidecars) that watches, from inside the pod's network
# namespace: whether the gateway (18789) and the collector's OTLP receiver
# (4318) are listening (from /proc/net/tcp*), and the collector's own count of
# accepted metric points (its internal telemetry on 127.0.0.1:8888). It prints
# a line whenever one of them changes, keeps running after SIGTERM, and exits
# 15 s after the gateway port closed (60 s at most). The gateway cannot send
# anything after it exited, so lingering does not change what is received.
frag_probe() {
  cat <<'EOF'
  sidecars:
    - name: otlp-probe
      image: docker.io/library/busybox:1.36.1
      imagePullPolicy: IfNotPresent
      terminationMessagePath: /dev/termination-log
      terminationMessagePolicy: File
      command: ["sh", "-c"]
      args:
        - |
          listening() {
            p=$(printf ':%04X' "$1")
            awk -v p="$p" '$4 == "0A" && substr($2, length($2) - 4) == p { f = 1 } END { exit !f }' /proc/net/tcp /proc/net/tcp6 2>/dev/null
          }
          accepted() {
            if m=$(wget -q -T 1 -O - http://127.0.0.1:8888/metrics 2>/dev/null); then
              printf '%s\n' "$m" | awk '/^otelcol_receiver_accepted_metric_points/ && /receiver="otlp"/ { s += $NF } END { printf "%d", s }'
            else
              printf 'unreachable'
            fi
          }
          term=0
          trap 'term=1; echo "probe: SIGTERM"' TERM
          echo "probe: started"
          last=""; after=0; closed=0
          while :; do
            gw=closed; listening 18789 && gw=listening
            col=closed; listening 4318 && col=listening
            cur="gateway:18789=$gw collector:4318=$col collector_accepted_points=$(accepted)"
            [ "$cur" = "$last" ] || { echo "$cur"; last=$cur; }
            if [ "$term" = 1 ]; then
              after=$((after + 1))
              [ "$gw" = closed ] && closed=$((closed + 1))
              if [ "$closed" -ge 75 ] || [ "$after" -ge 300 ]; then echo "probe: exiting"; exit 0; fi
            fi
            sleep 0.2
          done
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          memory: 64Mi
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: [ALL]
EOF
}

apply_instance() { # name, then the YAML on stdin
  cat >"$OUT/instance-$1.yaml"
  kubectl apply -f "$OUT/instance-$1.yaml" >/dev/null
  log "applied instance $1"
}

wait_ready() { # name [timeout]
  local pod="$1-0" deadline=$((SECONDS + ${2:-900}))
  until kubectl -n "$NS" get pod "$pod" >/dev/null 2>&1; do
    ((SECONDS < deadline)) || { log "pod $pod never created"; return 1; }
    sleep 2
  done
  if ! kubectl -n "$NS" wait "pod/$pod" --for=condition=Ready --timeout="$((deadline - SECONDS))s" >/dev/null; then
    log "pod $pod not Ready"
    return 1
  fi
}

wait_sts_settled() { # name [timeout]
  local deadline=$((SECONDS + ${2:-900})) s
  while ((SECONDS < deadline)); do
    s="$(kubectl -n "$NS" get sts "$1" -o json | jq -r '[
      .metadata.generation == .status.observedGeneration,
      .status.currentRevision == .status.updateRevision,
      (.status.readyReplicas // 0) == .spec.replicas,
      (.status.updatedReplicas // 0) == .spec.replicas] | all')"
    [ "$s" = true ] && return 0
    sleep 5
  done
  log "statefulset $1 did not settle"
  return 1
}

pod_uid() { kubectl -n "$NS" get pod "$1-0" -o jsonpath='{.metadata.uid}' 2>/dev/null || true; }
sts_gen() { kubectl -n "$NS" get sts "$1" -o jsonpath='{.metadata.generation}'; }

pod_state() {
  kubectl -n "$NS" get pod "$1-0" -o json 2>/dev/null | jq -r '
    "pod:            uid \(.metadata.uid[0:8]), phase \(.status.phase), node \(.spec.nodeName // "-")"
      + (if .status.reason then ", reason \(.status.reason)" else "" end),
    (if .status.message then "pod message:    \(.status.message)" else empty end),
    "pod Ready:      " + ([.status.conditions[]? | select(.type == "Ready") | .status] | first // "?"),
    (.status.initContainerStatuses[]? | "  init \(.name): " + (.state | keys[0])
      + (if .state.terminated then " (\(.state.terminated.reason))" elif .state.waiting then " (\(.state.waiting.reason))" else "" end)
      + ", restarts \(.restartCount)"),
    (.status.containerStatuses[]? | "  container \(.name): " + (.state | keys[0])
      + (if .state.waiting then " (\(.state.waiting.reason))" else "" end)
      + ", ready \(.ready), restarts \(.restartCount)")' || echo "pod $1-0: not found"
}

# Record the StatefulSet layout and pod state; prints the saved template path.
snapshot() { # name label
  local name="$1" label="$2" tpl
  # Runs in $(...) at most call sites, so a counter would not advance here.
  tpl="$OUT/tpl-$name-$(date +%s%N).json"
  kubectl -n "$NS" get sts "$name" -o json | jq -S .spec.template >"$tpl"
  {
    echo ""
    echo "#### \`$name\`: $label"
    echo ""
    echo '```text'
    echo "operator:       $(op_image) $(op_args)"
    echo "instance phase: $(kubectl -n "$NS" get openclawinstance "$name" -o jsonpath='{.status.phase}')"
    kubectl -n "$NS" get sts "$name" -o json | jq -r '
      "statefulset:    generation \(.metadata.generation), revision \(.status.updateRevision)",
      "initContainers: " + ([.spec.template.spec.initContainers[]? | .name + (if .restartPolicy then " (restartPolicy: \(.restartPolicy))" else "" end)] | join(", ")),
      "containers:     " + ([.spec.template.spec.containers[].name] | join(", "))'
    pod_state "$name"
    echo '```'
  } >>"$REPORT"
  echo "$tpl"
}

compare_tpl() { # before after label
  if diff -q "$1" "$2" >/dev/null; then
    rep ""
    rep "Pod template $3: **identical**."
  else
    local d="$OUT/diff-$(basename "$1" .json)-vs-$(basename "$2" .json).txt"
    diff -u "$1" "$2" >"$d" || true
    rep ""
    rep "Pod template $3: changed ($(grep -c '^[-+][^-+]' "$d") lines, \`$(basename "$d")\` in the artifact)."
  fi
}

# Print a line whenever the pod (uid, phase, collector state) changes.
observe() { # name seconds
  local name="$1" end=$((SECONDS + $2)) last="" cur uid phase
  local -A seen=() failed=() ran=()
  rep ""
  rep '```text'
  while ((SECONDS < end)); do
    uid=""
    phase=""
    read -r uid phase < <(kubectl -n "$NS" get pod "$name-0" -o jsonpath='{.metadata.uid} {.status.phase}' 2>/dev/null || true) || true
    if [ -n "${uid:-}" ]; then
      seen[$uid]=1
      [ "${phase:-}" = Failed ] && failed[$uid]=1
      [ "${phase:-}" = Running ] && ran[$uid]=1
    fi
    cur="$(kubectl -n "$NS" get pod "$name-0" -o json 2>/dev/null | jq -r '
      "pod \(.metadata.uid[0:8]) \(.status.phase)"
      + (if .status.reason then " reason=\(.status.reason)" else "" end)
      + " init done \([.status.initContainerStatuses[]? | select(.state.terminated.reason == "Completed")] | length)/\([.status.initContainerStatuses[]?] | length)"
      + " otel-collector=" + ([(.status.initContainerStatuses // []) + (.status.containerStatuses // []) | .[] | select(.name == "otel-collector") | (.state | keys[0])] | first // "-")
      + " ready=" + ([.status.conditions[]? | select(.type == "Ready") | .status] | first // "?")' || echo "pod absent")"
    if [ "$cur" != "$last" ]; then
      rep "$(date -u +%H:%M:%S) $cur"
      last="$cur"
    fi
    sleep 2
  done
  rep '```'
  rep ""
  rep "Pods named \`$name-0\` seen in ${2} s: ${#seen[@]}; Failed: ${#failed[@]}; Running at some point: ${#ran[@]}."
}

events_for() { # object names...
  local names
  names="$(printf '%s\n' "$@" | jq -R . | jq -s .)"
  kubectl -n "$NS" get events -o json | jq -r --argjson n "$names" '
    .items | map(select(.involvedObject.name as $o | $n | index($o)))
    | sort_by(.lastTimestamp // .eventTime // .firstTimestamp)
    | .[] | "\(.involvedObject.kind)/\(.involvedObject.name) \(.type) \(.reason) x\(.count // 1): \(.message)"' |
    tail -20 | cut -c1-320
}

collector_restart_policy() { # name
  kubectl -n "$NS" get sts "$1" -o json | jq -r '
    ([.spec.template.spec.initContainers[]? | select(.name == "otel-collector")] | first) as $i
    | if $i then "otel-collector stored as an init container, restartPolicy: \($i.restartPolicy // "unset")"
      else "otel-collector stored as a regular container" end'
}

# --- commands --------------------------------------------------------------------

cmd_upgrade_128() {
  local path="${ARG:?direct or via-base}" t_prev t_mid t_branch uid0 gen0 restarts0
  rep "### Kubernetes 1.28: upgrade from chart $PREV_CHART to this branch (path: $path)"
  cluster_info

  helm_prev
  op_wait_leader 5
  kubectl create namespace "$NS" >/dev/null
  instance_header existing | apply_instance existing
  wait_ready existing
  t_prev="$(snapshot existing "default instance created by the previous release")"

  if [ "$path" = via-base ]; then
    helm_local "$BASE_DIR/charts/openclaw-operator" base
    op_wait_leader 30
    wait_sts_settled existing
    t_mid="$(snapshot existing "after the upgrade to main at the PR's merge base")"
    compare_tpl "$t_prev" "$t_mid" "previous release -> merge base"
    t_prev="$t_mid"
  fi

  uid0="$(pod_uid existing)"
  gen0="$(sts_gen existing)"
  restarts0="$(kubectl -n "$NS" get pod existing-0 -o jsonpath='{range .status.containerStatuses[*]}{.restartCount} {end}')"
  helm_local ./charts/openclaw-operator branch
  op_wait_leader 90
  decision
  wait_sts_settled existing
  t_branch="$(snapshot existing "after the upgrade to this branch")"
  compare_tpl "$t_prev" "$t_branch" "before -> after the upgrade to this branch"
  rep ""
  rep "Across the upgrade to this branch: StatefulSet generation $gen0 -> $(sts_gen existing);" \
    "pod uid ${uid0:0:8} -> $(pod_uid existing | cut -c1-8);" \
    "container restarts [$restarts0] -> [$(kubectl -n "$NS" get pod existing-0 -o jsonpath='{range .status.containerStatuses[*]}{.restartCount} {end}')]."

  instance_header fresh | apply_instance fresh
  wait_ready fresh
  snapshot fresh "default instance created by this branch" >/dev/null

  rep ""
  rep "#### Negative control: \`--native-sidecars=true\` forced on this 1.28 cluster"
  helm_local ./charts/openclaw-operator branch --set nativeSidecars=true
  op_wait_leader 5
  decision
  observe fresh 240
  rep ""
  rep "$(collector_restart_policy fresh)"
  snapshot fresh "after 240 s with forced native sidecars" >/dev/null
  rep ""
  rep '```text'
  events_for fresh fresh-0 >>"$REPORT" || true
  rep '```'
}

cmd_mixed() {
  rep "### Mixed versions: 1.29 control plane, 1.28 worker"
  cluster_info
  helm_local ./charts/openclaw-operator branch
  op_wait_leader 5
  decision
  kubectl create namespace "$NS" >/dev/null
  { instance_header on-worker; frag_node "$WORKER_NODE"; } | apply_instance on-worker
  wait_ready on-worker
  snapshot on-worker "instance pinned to the 1.28 worker, auto detection" >/dev/null

  rep ""
  rep "#### Negative control: \`--native-sidecars=true\` forced"
  helm_local ./charts/openclaw-operator branch --set nativeSidecars=true
  op_wait_leader 5
  decision
  { instance_header on-cp; frag_node "$CP_NODE" tolerate; } | apply_instance on-cp
  rep ""
  rep "\`on-worker\` (1.28 kubelet) after the forced switch:"
  observe on-worker 240
  rep ""
  rep "$(collector_restart_policy on-worker)"
  snapshot on-worker "1.28 worker, 240 s after the forced switch" >/dev/null
  rep ""
  rep '```text'
  events_for on-worker on-worker-0 >>"$REPORT" || true
  rep '```'
  if wait_ready on-cp 300; then :; fi
  snapshot on-cp "same forced rendering pinned to the 1.29 control plane" >/dev/null
}

FOLLOW_PIDS=()
WATCH_PID=""

start_followers() { # pod prefix containers...
  local pod="$1" prefix="$2" c
  shift 2
  FOLLOW_PIDS=()
  for c in "$@"; do
    kubectl -n "$NS" logs -f --timestamps "$pod" -c "$c" >"$prefix.$c.log" 2>&1 &
    FOLLOW_PIDS+=("$!")
  done
  kubectl -n "$NS" get pod "$pod" -w --output-watch-events -o json >"$prefix.watch.json" 2>/dev/null &
  WATCH_PID="$!"
}

stop_followers() {
  local deadline=$((SECONDS + 90)) p
  for p in "${FOLLOW_PIDS[@]}"; do
    while kill -0 "$p" 2>/dev/null && ((SECONDS < deadline)); do sleep 1; done
    kill "$p" 2>/dev/null || true
  done
  sleep 3
  kill "$WATCH_PID" 2>/dev/null || true
  wait 2>/dev/null || true
}

delete_and_record() { # name prefix label
  local name="$1" prefix="$2" label="$3" pod="$1-0" uid t_del t_gone
  uid="$(pod_uid "$name")"
  t_del="$(now_ts)"
  kubectl -n "$NS" delete pod "$pod" --wait=true --timeout=600s >/dev/null
  t_gone="$(now_ts)"
  stop_followers
  python3 "$ANALYZE" report --label "$label" --deleted "$t_del" --gone "$t_gone" --uid "$uid" \
    --prefix "$prefix" >>"$REPORT"
  kubectl -n "$NS" delete openclawinstance "$name" --wait=true --timeout=300s >/dev/null || true
}

# Instance with the probe: wait for two periodic batches, delete mid-interval.
# Returns 2 when no batch arrived at all.
probe_run() { # layout
  local layout="$1" name="probe-$1-$PLUGIN" prefix info count last interval wait_s
  prefix="$OUT/$name"
  { instance_header "$name"; frag_plugin; frag_probe; } | apply_instance "$name"
  wait_ready "$name" || return 1
  snapshot "$name" "$layout layout, with the probe sidecar (plugin config: $PLUGIN)" >/dev/null
  start_followers "$name-0" "$prefix" otlp-probe openclaw otel-collector
  local deadline=$((SECONDS + 210))
  while :; do
    info="$(python3 "$ANALYZE" batches "$prefix.otlp-probe.log")"
    read -r count last interval <<<"$info"
    ((count >= 2 || SECONDS >= deadline)) && break
    sleep 5
  done
  if ((count == 0)); then
    rep ""
    rep "No OTLP batch reached the collector within 210 s after Ready (plugin config: $PLUGIN). Last probe lines:"
    rep ""
    rep '```text'
    tail -3 "$prefix.otlp-probe.log" >>"$REPORT" || true
    rep '```'
    kill "${FOLLOW_PIDS[@]}" "$WATCH_PID" 2>/dev/null || true
    wait 2>/dev/null || true
    kubectl -n "$NS" delete openclawinstance "$name" --wait=true --timeout=300s >/dev/null || true
    return 2
  fi
  wait_s="$(python3 -c "import sys,time; l,i=float(sys.argv[1]),float(sys.argv[2]); i=i if i>0 else 60; print(max(0, int(l + i/2 - time.time())))" "$last" "$interval")"
  log "$count batches, interval ${interval}s; deleting in ${wait_s}s (mid-interval)"
  sleep "$wait_s"
  delete_and_record "$name" "$prefix" "$layout layout, probe sidecar"
}

# Instance without any extra container: shutdown timing only.
plain_run() { # layout
  local layout="$1" name="plain-$1" prefix
  prefix="$OUT/$name"
  { instance_header "$name"; frag_plugin; } | apply_instance "$name"
  wait_ready "$name" || return 1
  snapshot "$name" "$layout layout, no extra containers" >/dev/null
  start_followers "$name-0" "$prefix" openclaw otel-collector
  sleep 90
  delete_and_record "$name" "$prefix" "$layout layout, no extra containers"
}

cmd_flush() {
  local rc
  rep "### Final OTLP batch on pod deletion, pods rendered by this branch"
  cluster_info
  kubectl create namespace "$NS" >/dev/null

  helm_local ./charts/openclaw-operator branch
  op_wait_leader 5
  rep ""
  rep "#### Native layout (\`--native-sidecars=auto\`)"
  decision
  rc=0
  probe_run native || rc=$?
  if ((rc == 2)); then
    PLUGIN=enabled
    rep ""
    rep "Retrying with \`spec.config.raw.plugins.entries.diagnostics-otel.enabled: true\`."
    probe_run native
  elif ((rc != 0)); then
    return "$rc"
  fi
  plain_run native

  helm_local ./charts/openclaw-operator branch --set nativeSidecars=false
  op_wait_leader 5
  rep ""
  rep "#### Regular layout (\`--native-sidecars=false\`, the layout on main)"
  decision
  probe_run regular
  plain_run regular
}

case "$CMD" in
  upgrade-128) cmd_upgrade_128 ;;
  mixed) cmd_mixed ;;
  flush) cmd_flush ;;
  *)
    echo "unknown command $CMD" >&2
    exit 2
    ;;
esac
log "done: $REPORT"
