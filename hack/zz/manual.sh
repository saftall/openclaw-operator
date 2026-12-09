#!/usr/bin/env bash
# Fork-only: the e2e scenario by hand on a throwaway kind cluster, watched
# until the gateway container is Ready, then once more after a pod
# recreation. Writes a summary to $1/summary.txt.
set -u -o pipefail
out="$1"
ns=test-omit-fsgroup-chromium-manual
inst=omit-fsgroup-chromium
pod="$inst-0"
pv=manual-chromium-root-owned
dir="/tmp/$pv"
node=e2e-test-control-plane
sum="$out/summary.txt"
t0=$(date +%s)
note() { echo "+$(( $(date +%s) - t0 ))s $*" | tee -a "$sum"; }

kubectl create ns "$ns"
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolume
metadata:
  name: $pv
spec:
  capacity:
    storage: 1Gi
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: $pv
  claimRef:
    namespace: $ns
    name: $inst-chromium-data
  hostPath:
    path: $dir
    type: DirectoryOrCreate
EOF
kubectl apply -f - <<EOF
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawInstance
metadata:
  name: $inst
  namespace: $ns
  annotations:
    openclaw.rocks/skip-backup: "true"
spec:
  image:
    repository: ghcr.io/openclaw/openclaw
    tag: latest
  chromium:
    enabled: true
    persistence:
      enabled: true
      storageClass: $pv
      size: 1Gi
  security:
    podSecurityContext:
      omitFSGroup: true
EOF

# state prints: uid8 chromiumReady chromiumRestarts openclawReady
state() {
  kubectl -n "$ns" get pod "$pod" -o json 2>/dev/null | jq -r '[
    .metadata.uid[0:8],
    ([.status.initContainerStatuses[]? | select(.name == "chromium") | .ready][0] // false),
    ([.status.initContainerStatuses[]? | select(.name == "chromium") | .restartCount][0] // 0),
    ([.status.containerStatuses[]? | select(.name == "openclaw") | .ready][0] // false)
  ] | map(tostring) | join(" ")'
}

volume() {
  docker exec "$node" sh -c "
    echo \"volume root \$(stat -c '%u:%g %a' '$dir'), entries \$(find '$dir' -mindepth 1 | wc -l), owned by 65534: \$(find '$dir' -mindepth 1 -uid 65534 | wc -l)\""
}

# wait_gateway NOT_UID: waits up to 8 minutes for a pod other than NOT_UID
# whose openclaw container is Ready.
wait_gateway() {
  local not="$1" s
  for _ in $(seq 1 160); do
    s=$(state)
    if [ -n "$s" ]; then
      set -- $s
      if [ "$1" != "$not" ] && [ "$4" = true ]; then
        note "pod $1: openclaw Ready, chromium ready=$2 restarts=$3, instance phase $(kubectl -n "$ns" get openclawinstance "$inst" -o jsonpath='{.status.phase}')"
        echo "$1"
        return 0
      fi
    fi
    sleep 3
  done
  note "TIMEOUT waiting for the gateway; last state: $(state)"
  return 1
}

: > "$sum"
note "created PV ($dir, DirectoryOrCreate) and instance"
first=$(wait_gateway none | tail -1) || { volume | tee -a "$sum"; exit 1; }
note "after the first pod: $(volume)"
kubectl -n "$ns" delete pod "$pod" --wait=false
note "deleted pod $first"
second=$(wait_gateway "$first" | tail -1) || { volume | tee -a "$sum"; exit 1; }
note "after the recreated pod $second: $(volume)"
kubectl delete ns "$ns" --wait=false
