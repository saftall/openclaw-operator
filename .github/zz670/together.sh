#!/usr/bin/env bash
# Fork-only evidence helper, never part of a pull request. Runs on a throwaway kind cluster in GitHub Actions.
# Usage: together.sh <tree> <out-dir> [count]
# Applies manifests that hold an instance and a self-config request for it, as a GitOps tool would, and counts the
# phases the requests end in. The instances are suspended, so no workload runs. Nothing is injected.
set -uo pipefail
tree="$1"
out="$2"
n="${3:-100}"
mkdir -p "$out"
kubectl create ns together > /dev/null
for i in $(seq 1 "$n"); do
  cat > "$out/pair.yaml" <<YAML
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawInstance
metadata: {name: p$i, namespace: together}
spec:
  suspended: true
  selfConfigure: {enabled: true, allowedActions: [skills]}
---
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawSelfConfig
metadata: {name: p$i, namespace: together}
spec: {instanceRef: p$i, addSkills: ["@anthropic/mcp-server-fetch"]}
YAML
  kubectl apply -f "$out/pair.yaml" > /dev/null || echo "apply $i failed"
done
for _ in $(seq 1 60); do
  open=$(kubectl get openclawselfconfigs -n together -o json | jq '[.items[] | select((.status.phase // "") == "")] | length')
  [ "$open" = 0 ] && break
  sleep 1
done
kubectl get openclawselfconfigs -n together -o json > "$out/requests.json"
kubectl get openclawinstances -n together -o json > "$out/instances.json"
{
  echo "tree: $tree, pairs applied: $n, instances present: $(jq '.items | length' "$out/instances.json")"
  jq -r '.items | group_by(.status.phase // "open")[] | "\(.[0].status.phase // "open"): \(length)"' "$out/requests.json"
  jq -r '[.items[] | select(.status.phase == "Failed" or .status.phase == "Denied") | .status.message] | .[0:3][]' "$out/requests.json"
  echo "instances with the skill: $(jq '[.items[] | select((.spec.skills // []) | index("@anthropic/mcp-server-fetch"))] | length' "$out/instances.json")"
} | tee "$out/summary.txt"
