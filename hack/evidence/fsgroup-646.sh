#!/usr/bin/env bash
# Evidence harness for stubbi/openclaw-operator#646 (recursive fsGroup handling
# on the data PVC). Runs on a kind cluster whose data volume is a real
# `local` PersistentVolume: kind's default local-path class provisions hostPath
# volumes, and the kubelet never applies fsGroup to hostPath, so it cannot show
# the walk at all.
#
# The walk is measured with the kubelet's own metric
# storage_operation_duration_seconds{operation_name="volume_apply_access_control"},
# which the kubelet records only when it actually walks a volume (not when
# OnRootMismatch skips it, and not when fsGroup is unset), plus the kubelet's
# "Setting volume ownership" log line.
#
# Usage: fsgroup-646.sh <scenario>
#   main-always          default pod security context (fsGroup 1000, policy unset)
#   main-onrootmismatch  fsGroupChangePolicy: OnRootMismatch, then a 2770 control
#   pr-omit-fresh        omitFSGroup: true from the first start
#   pr-omit-migrate      default first, then omitFSGroup: true on the same instance
#   pr-omit-restricted   restricted namespace, omitFSGroup + fixOwnership: false
set -euo pipefail

SCENARIO="${1:?scenario}"
CLUSTER="${CLUSTER:-evidence}"
NODE="${CLUSTER}-control-plane"
NS="fsgroup-evidence"
NAME="evidence"
POD="${NAME}-0"
OC_TAG="${OC_TAG:-2026.12.3}"
N_DIRS="${N_DIRS:-1000}"
N_FILES="${N_FILES:-1000}"
HOST_PV=/mnt/pv/data # bind-mounted into the node at /pv/data
OUT="${OUT:-evidence-out}"
mkdir -p "$OUT"
REPORT="$OUT/report-${SCENARIO}.md"
: >"$REPORT"

log() { echo "[$(date -u +%H:%M:%SZ)] $*" >&2; }
rep() { echo "$*" >>"$REPORT"; }

# --- measurements ------------------------------------------------------------

# "<count> <sum-seconds>" of the kubelet's fsGroup walks on local volumes.
walk_metric() {
  kubectl get --raw "/api/v1/nodes/${NODE}/proxy/metrics" | awk '
    /^storage_operation_duration_seconds_(sum|count)\{/ &&
    /operation_name="volume_apply_access_control"/ &&
    /volume_plugin="kubernetes.io\/local-volume"/ {
      if ($1 ~ /_sum\{/) s += $2; else c += $2
    }
    END { printf "%d %.3f\n", c, s }'
}

kubelet_walk_lines() {
  docker exec "$NODE" journalctl -u kubelet --no-pager 2>/dev/null |
    grep -c "Setting volume ownership for .*${1:-}" || true
}

host_mode() { sudo stat -c '%a %u:%g' "$1" 2>/dev/null || echo "missing"; }

cond_time() {
  kubectl -n "$NS" get pod "$POD" -o jsonpath="{.status.conditions[?(@.type==\"$1\")].lastTransitionTime}"
}

secs_between() { echo $(($(date -d "$2" +%s) - $(date -d "$1" +%s))); }

wait_pod_ready() {
  local deadline=$((SECONDS + ${1:-900}))
  until kubectl -n "$NS" get pod "$POD" >/dev/null 2>&1; do
    ((SECONDS < deadline)) || { log "pod never created"; return 1; }
    sleep 2
  done
  if ! kubectl -n "$NS" wait "pod/$POD" --for=condition=Ready --timeout="$((deadline - SECONDS))s" >/dev/null; then
    log "pod not Ready"
    kubectl -n "$NS" get pod "$POD" -o wide || true
    kubectl -n "$NS" describe pod "$POD" | tail -40 || true
    return 1
  fi
}

modes_block() {
  local label="$1"
  rep ""
  rep "Modes ${label} (host view of the PV, \`stat -c '%a %u:%g'\`):"
  rep ""
  rep '```text'
  rep "volume root (~/.openclaw)                      $(host_mode "$HOST_PV")"
  rep "evidence-bulk/d0000                            $(host_mode "$HOST_PV/evidence-bulk/d0000")"
  rep "evidence-bulk/d0000/f0000                      $(host_mode "$HOST_PV/evidence-bulk/d0000/f0000")"
  rep "credentials/github/system/ghp_evidence         $(host_mode "$HOST_PV/credentials/github/system/ghp_evidence")"
  rep "credentials/github/system/ghp_evidence/hosts.yml $(host_mode "$HOST_PV/credentials/github/system/ghp_evidence/hosts.yml")"
  rep ".cache (~/.cache, subPath of the PV)            $(host_mode "$HOST_PV/.cache")"
  rep "tmp (~/.openclaw/tmp)                          $(host_mode "$HOST_PV/tmp")"
  if [ -e "$HOST_PV/evidence-new/private.txt" ]; then
    rep "evidence-new/private.txt                       $(host_mode "$HOST_PV/evidence-new/private.txt")"
  fi
  rep '```'
}

pod_security_context() {
  kubectl -n "$NS" get pod "$POD" -o jsonpath='{.spec.securityContext}'
}

# Restart the pod (or let a rollout replace it) and report what the kubelet did
# while mounting the data volume.
measure_mount() {
  local label="$1" action="$2"
  local before after walks_before walks_after t0 t1
  before="$(walk_metric)"
  walks_before="$(kubelet_walk_lines)"
  t0=$(date +%s)
  case "$action" in
  delete) kubectl -n "$NS" delete pod "$POD" --wait=true >/dev/null ;;
  rollout)
    # The operator has just changed the pod template; wait for the new revision.
    kubectl -n "$NS" rollout status "statefulset/$NAME" --timeout=900s >/dev/null
    ;;
  esac
  local ready_ok=yes
  if ! wait_pod_ready "${READY_TIMEOUT:-900}"; then ready_ok=no; fi
  t1=$(date +%s)
  after="$(walk_metric)"
  walks_after="$(kubelet_walk_lines)"

  local c0 s0 c1 s1
  read -r c0 s0 <<<"$before"
  read -r c1 s1 <<<"$after"
  local walks=$((c1 - c0))
  local walk_secs
  walk_secs=$(awk -v a="$s0" -v b="$s1" 'BEGIN { printf "%.2f", b - a }')
  local sched init_ready ready
  sched="$(cond_time PodScheduled)"
  init_ready="$(cond_time PodReadyToStartContainers)"
  ready="$(cond_time Ready)"

  rep ""
  rep "### ${label}"
  rep ""
  rep "| Measure | Value |"
  rep "| --- | --- |"
  rep "| pod securityContext | \`$(pod_security_context)\` |"
  rep "| kubelet fsGroup walks during this mount (\`volume_apply_access_control\` count delta) | ${walks} |"
  rep "| time the kubelet spent in those walks (sum delta) | ${walk_secs} s |"
  rep "| kubelet \"Setting volume ownership\" log lines during this mount | $((walks_after - walks_before)) |"
  rep "| PodScheduled -> PodReadyToStartContainers (volumes mounted, sandbox up) | $(secs_between "$sched" "$init_ready") s |"
  if [ "$ready_ok" = yes ]; then
    rep "| PodScheduled -> Ready | $(secs_between "$sched" "$ready") s |"
  else
    local restarts
    restarts="$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[?(@.name=="openclaw")].restartCount}')"
    rep "| PodScheduled -> Ready | **never Ready** within ${READY_TIMEOUT:-900} s; gateway container restarts: ${restarts} |"
    POD_FAILED=yes
  fi
  rep "| delete/rollout -> Ready (wall clock) | $((t1 - t0)) s |"
  local ev
  ev="$(kubectl -n "$NS" get events --field-selector "involvedObject.name=${POD},reason=VolumePermissionChangeInProgress" -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null | tail -1)"
  rep "| VolumePermissionChangeInProgress event (kubelet emits it after 30 s) | ${ev:-none} |"
  if [ "$ready_ok" = no ]; then
    rep ""
    rep "Gateway errors that mention group/world-writable ancestors (current + previous container, deduplicated):"
    rep ""
    rep '```text'
    { kubectl -n "$NS" logs "$POD" -c openclaw --previous 2>/dev/null; kubectl -n "$NS" logs "$POD" -c openclaw 2>/dev/null; } |
      grep -o 'Temp workspace ancestor "[^"]*" is group/world writable without sticky protection' | sort | uniq -c >>"$REPORT" || true
    rep '```'
  fi
}

# --- setup -------------------------------------------------------------------

fresh_volume_root() {
  # A freshly formatted block volume has a root:root 0755 root directory.
  sudo rm -rf "$HOST_PV"
  sudo mkdir -p "$HOST_PV"
  sudo chown "${1:-0:0}" "$HOST_PV"
  sudo chmod "${2:-0755}" "$HOST_PV"
}

apply_storage() {
  kubectl apply -f - >/dev/null <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: local-evidence
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Retain
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: pv-evidence
spec:
  capacity:
    storage: 20Gi
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-evidence
  local:
    path: /pv/data
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: [${NODE}]
EOF
}

create_namespace() {
  kubectl create namespace "$NS" >/dev/null
  if [ "${1:-}" = restricted ]; then
    kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted >/dev/null
  fi
}

# $1 = YAML for spec.security.podSecurityContext (indented 6), $2 = extra spec.storage YAML (indented 4)
create_instance() {
  local psc="${1:-}" storage_extra="${2:-}"
  {
    cat <<EOF
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawInstance
metadata:
  name: ${NAME}
  namespace: ${NS}
  annotations:
    openclaw.rocks/skip-backup: "true"
spec:
  image:
    repository: ghcr.io/openclaw/openclaw
    tag: "${OC_TAG}"
  storage:
${storage_extra}
    persistence:
      size: 10Gi
      storageClass: local-evidence
EOF
    if [ -n "$psc" ]; then
      printf '  security:\n    podSecurityContext:\n%s\n' "$psc"
    fi
  } | tee "$OUT/instance-${SCENARIO}.yaml" | kubectl apply -f - >/dev/null
}

populate() {
  log "populating ${N_DIRS}x${N_FILES} owner-only files on the PV"
  local t0=$SECONDS
  sudo python3 - "$HOST_PV" "$N_DIRS" "$N_FILES" <<'PY'
import os, sys
root, nd, nf = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
def mk(p):
    os.makedirs(p, exist_ok=True)
    os.chown(p, 1000, 1000)
    os.chmod(p, 0o700)
bulk = os.path.join(root, "evidence-bulk")
mk(bulk)
for d in range(nd):
    dp = os.path.join(bulk, "d%04d" % d)
    mk(dp)
    for f in range(nf):
        fd = os.open(os.path.join(dp, "f%04d" % f), os.O_CREAT | os.O_WRONLY, 0o600)
        os.fchown(fd, 1000, 1000)
        os.fchmod(fd, 0o600)
        os.close(fd)
# A managed GitHub profile laid out like the one in #633.
prof = os.path.join(root, "credentials", "github", "system", "ghp_evidence")
for p in (os.path.join(root, "credentials"), os.path.join(root, "credentials", "github"),
          os.path.join(root, "credentials", "github", "system"), prof):
    mk(p)
fp = os.path.join(prof, "hosts.yml")
with open(fp, "w") as fh:
    fh.write("placeholder: not-a-credential\n")
os.chown(fp, 1000, 1000)
os.chmod(fp, 0o600)
PY
  rep ""
  rep "Populated $((N_DIRS * N_FILES)) files (0600) in ${N_DIRS} directories (0700), all 1000:1000, in $((SECONDS - t0)) s."
}

header() {
  rep "## Scenario \`${SCENARIO}\`"
  rep ""
  rep "- operator: $(git rev-parse --short HEAD) ($(git log -1 --format=%s | cut -c1-80))"
  rep "- OpenClaw image: ghcr.io/openclaw/openclaw:${OC_TAG}"
  rep "- Kubernetes: $(kubectl version -o json | python3 -c 'import sys,json;print(json.load(sys.stdin)["serverVersion"]["gitVersion"])') (kind), data volume = \`local\` PV on the node"
}

# --- scenarios ---------------------------------------------------------------

header
apply_storage

case "$SCENARIO" in
main-always)
  fresh_volume_root
  create_namespace
  create_instance ""
  wait_pod_ready 1200
  modes_block "after the first start (gateway running)"
  populate
  modes_block "after populating"
  measure_mount "Pod recreated (default policy)" delete
  modes_block "after the restart"
  ;;

main-onrootmismatch)
  fresh_volume_root
  create_namespace
  create_instance "      fsGroupChangePolicy: OnRootMismatch"
  wait_pod_ready 1200
  modes_block "after the first start (gateway running)"
  populate
  measure_mount "Pod recreated, OnRootMismatch, root as left by the gateway" delete
  modes_block "after the restart"
  # Control: give the root exactly what OnRootMismatch wants (gid = fsGroup,
  # g+rwx, setgid) and recreate the pod. If the kubelet now skips the walk, the
  # gateway's 0700 on the root is what made it walk above.
  sudo chmod 2770 "$HOST_PV"
  sudo chown 1000:1000 "$HOST_PV"
  rep ""
  rep "Control: host \`chmod 2770\` + \`chown 1000:1000\` on the volume root while the pod runs: $(host_mode "$HOST_PV")"
  measure_mount "Pod recreated, OnRootMismatch, root set to 2770 before the restart (control)" delete
  modes_block "after the control restart (gateway running again)"
  ;;

pr-omit-migrate)
  fresh_volume_root
  create_namespace
  create_instance ""
  wait_pod_ready 1200
  populate
  measure_mount "Existing instance, default policy, pod recreated" delete
  modes_block "after the default restart"
  log "opting the running instance into omitFSGroup"
  kubectl -n "$NS" patch openclawinstance "$NAME" --type merge \
    -p '{"spec":{"security":{"podSecurityContext":{"omitFSGroup":true}}}}' >/dev/null
  # Wait until the operator has rendered the new template.
  for _ in $(seq 1 60); do
    if ! kubectl -n "$NS" get sts "$NAME" -o jsonpath='{.spec.template.spec.securityContext}' | grep -q fsGroup; then break; fi
    sleep 2
  done
  measure_mount "Same instance after omitFSGroup: true (rollout)" rollout
  sudo install -d -o 1000 -g 1000 -m 0700 "$HOST_PV/evidence-new"
  sudo sh -c "umask 077; echo private > '$HOST_PV/evidence-new/private.txt'"
  sudo chown 1000:1000 "$HOST_PV/evidence-new/private.txt"
  measure_mount "Pod recreated again with omitFSGroup: true" delete
  modes_block "after the omitFSGroup restarts"
  rep ""
  rep "Gateway write check: \`$(kubectl -n "$NS" exec "$POD" -c openclaw -- sh -c 'touch ~/.openclaw/.write-check && stat -c "%a %u:%g" ~/.openclaw/.write-check && rm ~/.openclaw/.write-check' 2>&1)\`"
  ;;

pr-omit-fresh)
  fresh_volume_root
  create_namespace
  create_instance "      omitFSGroup: true"
  wait_pod_ready 1200
  modes_block "after the first start (gateway running)"
  populate
  measure_mount "omitFSGroup from the start, pod recreated" delete
  measure_mount "omitFSGroup from the start, pod recreated a second time" delete
  modes_block "after both restarts"
  ;;

pr-omit-restricted)
  # Ownership managed out of band: the volume root already belongs to the gateway UID.
  fresh_volume_root 1000:1000 0700
  create_namespace restricted
  create_instance "      omitFSGroup: true" "    fixOwnership: false"
  wait_pod_ready 1200
  rep ""
  rep "Admitted in a namespace enforcing \`restricted\`; init containers: \`$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.spec.initContainers[*].name}')\`"
  populate
  measure_mount "Restricted namespace, omitFSGroup + fixOwnership: false, pod recreated" delete
  modes_block "after the restart"
  ;;

*)
  echo "unknown scenario $SCENARIO" >&2
  exit 2
  ;;
esac

rep ""
rep "Kubelet log lines for this run (\"Setting volume ownership\" warnings):"
rep ""
rep '```text'
docker exec "$NODE" journalctl -u kubelet --no-pager 2>/dev/null | grep "Setting volume ownership" | sed -E 's/^([A-Z][a-z]{2} [0-9 ]+ [0-9:]+).*(Setting volume ownership for )([^ ]+)(.*)/\1 \2.\/\3 .../' | sed -E 's#/var/lib/kubelet/pods/[^/]+/#/var/lib/kubelet/pods/<uid>/#' | tail -20 >>"$REPORT" || true
rep '```'
cat "$REPORT"
if [ "${POD_FAILED:-no}" = yes ] && [ "${EXPECT_FAILURE:-no}" != yes ]; then
  exit 1
fi
