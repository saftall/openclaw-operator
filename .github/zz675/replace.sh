#!/usr/bin/env bash
# Fork-only evidence helper, never part of a pull request. Runs on a throwaway kind cluster in GitHub Actions.
# Usage: replace.sh <tree> <out-dir>
# An admission policy webhook without a backend blocks only the self-config applies. While a request waits, its
# instance is deleted and another one with the same name is created. Then the webhook goes away.
# Nothing is changed or injected in the operator.
set -uo pipefail
tree="$1"
out="$2"
mkdir -p "$out"
s="$out/summary.txt"
echo "tree: $tree, $(kubectl version -o json | jq -r '.serverVersion.gitVersion')" > "$s"
kubectl create ns replace > /dev/null

instance() {
  cat <<YAML
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawInstance
metadata: {name: $1, namespace: replace, annotations: {openclaw.rocks/skip-backup: "true"}}
spec:
  suspended: true
  skills: [$2]
  selfConfigure: {enabled: true, allowedActions: [skills]}
YAML
}
request() {
  cat <<YAML
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawSelfConfig
metadata: {name: req-$1, namespace: replace}
spec: {instanceRef: $1, addSkills: ["@anthropic/mcp-server-fetch"]}
YAML
}
show() {
  echo "$1" >> "$s"
  for n in same replaced; do
    echo "  $n: request=$(kubectl get openclawselfconfig "req-$n" -n replace -o json 2>/dev/null | jq -c '[.status.phase, .status.message, .metadata.ownerReferences[0].uid]' || true)" >> "$s"
    echo "  $n: instance=$(kubectl get openclawinstance "$n" -n replace --show-managed-fields -o json 2>/dev/null | jq -c '{uid: .metadata.uid, skills: .spec.skills, selfConfigApplied: ([.metadata.managedFields[]?.manager] | index("openclaw-selfconfig") != null)}' || true)" >> "$s"
  done
}

instance same first-skill | kubectl apply -f - > /dev/null
instance replaced first-skill | kubectl apply -f - > /dev/null
sleep 5

cat <<'YAML' | kubectl apply -f - > /dev/null
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata: {name: block-self-config}
webhooks:
  - name: block-self-config.example.com
    admissionReviewVersions: [v1]
    sideEffects: None
    failurePolicy: Fail
    timeoutSeconds: 2
    clientConfig: {service: {name: nobody, namespace: replace, path: /}}
    matchConditions:
      - {name: self-config-only, expression: "has(request.options.fieldManager) && request.options.fieldManager == 'openclaw-selfconfig'"}
    rules:
      - {apiGroups: [openclaw.rocks], apiVersions: [v1alpha1], operations: [CREATE, UPDATE], resources: [openclawinstances]}
YAML
sleep 3

kubectl get openclawselfconfig -n replace -w -o json 2>/dev/null \
  | jq --unbuffered -c 'select(.metadata.name == "req-replaced") | [.status.phase, .status.message, .metadata.ownerReferences[0].uid, .metadata.deletionTimestamp]' > "$out/watch.txt" &
watcher=$!
request same | kubectl apply -f - > /dev/null
request replaced | kubectl apply -f - > /dev/null

# The attempts are about 10 s and then 20 s after the request by now, so the swap falls between two of them.
sleep 12
show "12 s after the requests, applies still blocked"
kubectl delete openclawinstance replaced -n replace --wait=true > /dev/null
instance replaced second-skill | kubectl create -f - > /dev/null
kubectl delete validatingwebhookconfiguration block-self-config > /dev/null
show "right after the swap, applies possible again"
for _ in $(seq 1 45); do
  p=$(kubectl get openclawselfconfig req-same -n replace -o jsonpath='{.status.phase}')
  q=$(kubectl get openclawselfconfig req-replaced -n replace -o jsonpath='{.status.phase}' 2>/dev/null || echo gone)
  [ "$p" = Applied ] && [ -n "$q" ] && break
  sleep 1
done
sleep 5
show "after the next attempts"
kill "$watcher" 2>/dev/null
{ echo "every state of req-replaced that a watch saw:"; uniq "$out/watch.txt" | sed 's/^/  /'; } >> "$s"
echo "events on req-replaced: $(kubectl get events -n replace --field-selector involvedObject.name=req-replaced -o json | jq -c '[.items[] | {type, reason, count}]')" >> "$s"
cat "$s"
