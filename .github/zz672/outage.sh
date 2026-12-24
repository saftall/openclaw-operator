#!/usr/bin/env bash
# Fork-only evidence helper, never part of a pull request. Runs on a throwaway kind cluster in GitHub Actions.
# Usage: outage.sh <tree> <out-dir>
# An admission webhook for OpenClawInstance updates has no backend, as while a policy engine restarts. A self-config
# request comes in, then the webhook goes away again. Nothing is changed or injected in the operator.
set -uo pipefail
tree="$1"
out="$2"
mkdir -p "$out"
s="$out/summary.txt"
echo "tree: $tree, $(kubectl version -o json | jq -r '.serverVersion.gitVersion')" > "$s"
kubectl create ns outage > /dev/null

cat <<'YAML' | kubectl apply -f - > /dev/null
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawInstance
metadata: {name: parent, namespace: outage}
spec:
  suspended: true
  skills: [existing-skill]
  selfConfigure: {enabled: true, allowedActions: [skills]}
YAML
sleep 5

cat <<'YAML' | kubectl apply -f - > /dev/null
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata: {name: outage}
webhooks:
  - name: outage.example.com
    admissionReviewVersions: [v1]
    sideEffects: None
    failurePolicy: Fail
    timeoutSeconds: 2
    clientConfig: {service: {name: nobody, namespace: outage, path: /}}
    rules:
      - {apiGroups: [openclaw.rocks], apiVersions: [v1alpha1], operations: [UPDATE], resources: [openclawinstances]}
YAML
sleep 3

cat <<'YAML' | kubectl apply -f - > /dev/null
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawSelfConfig
metadata: {name: req, namespace: outage}
spec: {instanceRef: parent, addSkills: ["@anthropic/mcp-server-fetch"]}
YAML

show() {
  echo "$1: phase=$(kubectl get openclawselfconfig req -n outage -o json | jq -c '[.status.phase, .status.message, (.status.completionTime != null)]') skills=$(kubectl get openclawinstance parent -n outage -o json | jq -c '.spec.skills')" >> "$s"
}
sleep 12
show "12 s into the outage"
echo "events on the request: $(kubectl get events -n outage --field-selector involvedObject.name=req -o json | jq -c '[.items[] | {type, reason, count, message}]')" >> "$s"
kubectl delete validatingwebhookconfiguration outage > /dev/null
t0=$(date +%s)
for _ in $(seq 1 60); do
  p=$(kubectl get openclawselfconfig req -n outage -o jsonpath='{.status.phase}')
  [ "$p" = Applied ] && break
  sleep 1
done
show "$(($(date +%s) - t0)) s after the outage"
kubectl -n openclaw-operator-system logs deploy/openclaw-operator-controller-manager --tail=-1 | grep -c "applying self-config changes" | sed 's/^/log lines about a retried apply: /' >> "$s"
cat "$s"
