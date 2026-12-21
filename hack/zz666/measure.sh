#!/usr/bin/env bash
# Fork-only evidence helper for stubbi/openclaw-operator#666, not part of any
# PR. One kind cluster, one instance, one PVC, one gateway image. The operator
# runs the main build first, then the branch build. For each, the instance pod
# is recreated N times and the init container timestamps are recorded from
# status.initContainerStatuses (1 s resolution). Then the operator alternates
# between the two builds N times (x-series), one pod roll per switch.
# Usage: measure.sh <main operator image> <branch operator image> <restarts> <out dir>
set -euo pipefail
main_img=$1
branch_img=$2
restarts=$3
out=$4
mkdir -p "$out"
ns=measure
pod=measure-0

kubectl create namespace "$ns"
cat <<'YAML' | kubectl apply -f -
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawInstance
metadata:
  name: measure
  namespace: measure
  annotations:
    openclaw.rocks/skip-backup: "true"
spec:
  image:
    repository: ghcr.io/openclaw/openclaw
    tag: latest
  availability:
    runtimeClassName: gvisor
  storage:
    persistence:
      size: 1Gi
YAML

# wait_ready <uid to leave behind> <init container that must be present>
wait_ready() {
  local prev=$1 want=$2 deadline=$((SECONDS + 900)) uid ready names
  while ((SECONDS < deadline)); do
    uid=$(kubectl -n "$ns" get pod "$pod" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
    if [[ -n $uid && $uid != "$prev" ]]; then
      ready=$(kubectl -n "$ns" get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
      names=$(kubectl -n "$ns" get pod "$pod" -o jsonpath='{.spec.initContainers[*].name}' 2>/dev/null || true)
      if [[ $ready == True && " $names " == *" $want "* ]]; then
        echo "$uid"
        return 0
      fi
    fi
    sleep 2
  done
  echo "timeout waiting for a Ready pod with $want" >&2
  kubectl -n "$ns" get pod "$pod" -o wide >&2 || true
  kubectl -n "$ns" describe pod "$pod" >&2 || true
  return 1
}

record() { # label
  kubectl -n "$ns" get pod "$pod" -o json > "$out/$1.json"
}

run_series() { # tree helper-name
  local tree=$1 helper=$2 uid i
  uid=$(wait_ready "${LAST_UID:-none}" "$helper")
  record "$tree-00"
  for i in $(seq 1 "$restarts"); do
    kubectl -n "$ns" delete pod "$pod" --wait=false >/dev/null
    uid=$(wait_ready "$uid" "$helper")
    record "$tree-$(printf %02d "$i")"
  done
  LAST_UID=$uid
}

echo "operator: main build"
run_series main init-plugin-runtime-deps
echo "operator: branch build"
kubectl -n openclaw-operator-system set image deployment/openclaw-operator-controller-manager manager="$branch_img"
kubectl -n openclaw-operator-system rollout status deployment/openclaw-operator-controller-manager --timeout=300s
run_series branch init-pip-plugin-runtime-deps

# Interleaved: switch the operator between the two builds before every start,
# so both series see the same history. Every switch rolls the pod once.
echo "interleaved: main build and branch build alternate"
for i in $(seq 1 "$restarts"); do
  for tree in main branch; do
    if [[ $tree == main ]]; then img=$main_img helper=init-plugin-runtime-deps; else img=$branch_img helper=init-pip-plugin-runtime-deps; fi
    kubectl -n openclaw-operator-system set image deployment/openclaw-operator-controller-manager manager="$img"
    kubectl -n openclaw-operator-system rollout status deployment/openclaw-operator-controller-manager --timeout=300s
    LAST_UID=$(wait_ready "$LAST_UID" "$helper")
    record "x$tree-$(printf %02d "$i")"
  done
done
echo "main image: $main_img, branch image: $branch_img"
