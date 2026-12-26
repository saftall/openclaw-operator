#!/usr/bin/env bash
# Fork-only evidence helper. Not part of any PR.
# The Namespace read under the chart's RBAC: cluster-wide or with
# watchNamespaces, then with the rule taken away, then restored.
# Usage: rbac.sh <cluster|watch> <new tree> <out>
set -euo pipefail
mode=$1 new=$2 OUT=$3
mkdir -p "$OUT"; : > "$OUT/summary.txt"
. "$(dirname "$0")/lib.sh"
trap 'rc=$?; dump > "$OUT/dump.txt" 2>&1 || true; exit $rc' EXIT

args=(--set image.repository=ghcr.io/evidence/openclaw-operator --set image.tag=new)
if [ "$mode" = watch ]; then args+=(--set 'watchNamespaces={open,restricted}'); fi

say "mode=$mode gateway=$GW_TAG new=$(git -C "$new" rev-parse --short HEAD)"
kubectl create namespace open
kubectl create namespace restricted
kubectl create namespace unwatched
kubectl label namespace restricted pod-security.kubernetes.io/enforce=restricted

say "1. fresh install, two instances with fixOwnership unset"
helm install op "$new/charts/openclaw-operator" -n "$OPNS" --create-namespace "${args[@]}" --wait --timeout 4m >/dev/null
sa=system:serviceaccount:$OPNS:$(kubectl -n "$OPNS" get deploy -o jsonpath='{.items[0].spec.template.spec.serviceAccountName}')
can() { kubectl auth can-i "$@" --as="$sa" 2>/dev/null || true; }
expect "the operator may get namespace open" eq "$(can get namespaces/open)" yes
expect "the operator may get namespace restricted" eq "$(can get namespaces/restricted)" yes
if [ "$mode" = watch ]; then
  expect "it may not get a namespace it does not watch" eq "$(can get namespaces/unwatched)" no
else
  expect "it may get any namespace" eq "$(can get namespaces/unwatched)" yes
fi
expect "it may not list namespaces" eq "$(can list namespaces)" no
for ns in open restricted; do new_instance "$ns"; done
chown_volume restricted
for ns in open restricted; do
  if ! wait_ready "$ns" none 300; then kubectl -n "$ns" delete pod claw-0 --wait=false; wait_ready "$ns" none 420; fi
  write_marker "$ns"
done
wait_current open 120 || true; wait_current restricted 120 || true
expect "open: init-data-owner runs" has "$(pod_inits open)" init-data-owner
expect "open: it gave the root-owned volume to the gateway" eq "$(volume_owner open | cut -d' ' -f1)" 1000:1000
expect "restricted: init-data-owner is left out, the pod is Ready" hasnt "$(pod_inits restricted)" init-data-owner
state "rule present"

say "2. take the namespaces rule away, restart the operator, then ask for a change"
role=$(kubectl get clusterrole -o json | jq -r '[.items[]|select(.metadata.name|startswith("op-"))|select(any(.rules[]?; .resources==["namespaces"]))|.metadata.name]|first')
kubectl get clusterrole "$role" -o json | jq 'del(.metadata.managedFields)|.rules |= map(select(.resources != ["namespaces"]))' | kubectl replace -f - >/dev/null
expect "the operator may no longer get namespace restricted" eq "$(can get namespaces/restricted)" no
declare -A uid gen
for ns in open restricted; do uid[$ns]=$(pod_uid "$ns"); gen[$ns]=$(sts_gen "$ns"); done
kubectl -n "$OPNS" rollout restart deployment >/dev/null; operator_ready >/dev/null
for ns in open restricted; do
  kubectl -n "$ns" patch openclawinstance/claw --type merge -p '{"spec":{"env":[{"name":"EVIDENCE_CHANGE","value":"1"}]}}' >/dev/null
done
sleep 60
for ns in open restricted; do
  expect "$ns: same pod, Ready, StatefulSet generation unchanged" \
    eq "$(pod_uid "$ns") $(pod_ready "$ns") $(sts_gen "$ns")" "${uid[$ns]} True ${gen[$ns]}"
  msg=$(kubectl -n "$ns" get events -o json | jq -r '[.items[]|select(.reason=="ReconcileFailed" and (.message|test("fixOwnership")))|.message]|first // "none"')
  expect "$ns: a ReconcileFailed event names the field and the permission" ne "$msg" none
  say "        $(echo "$msg" | cut -c1-420)"
  say "        instance: $(kubectl -n "$ns" get openclawinstance claw -o json | jq -c '{phase:.status.phase,ready:(.status.conditions//[]|map(select(.type=="Ready"))|first|{status,reason})}')"
done

say "3. rule still missing, explicit value in restricted"
kubectl -n restricted patch openclawinstance/claw --type merge -p '{"spec":{"storage":{"fixOwnership":false}}}' >/dev/null
sleep 20
expect "restricted: the change is rolled out without the lookup" wait_current restricted 420
expect "restricted: the pod has the requested change" eq "$(j restricted pod/claw-0 '{.spec.containers[?(@.name=="openclaw")].env[?(@.name=="EVIDENCE_CHANGE")].value}')" 1
expect "restricted: data is readable" marker_kept restricted

say "4. rule restored, nothing else touched"
helm upgrade op "$new/charts/openclaw-operator" -n "$OPNS" "${args[@]}" --force-conflicts --server-side=true >/dev/null 2>"$OUT/helm4.err" ||
  helm upgrade op "$new/charts/openclaw-operator" -n "$OPNS" "${args[@]}" --force >/dev/null 2>"$OUT/helm3.err" || true
if [ "$(can get namespaces/open)" != yes ]; then
  helm template op "$new/charts/openclaw-operator" -n "$OPNS" "${args[@]}" --show-only templates/rbac.yaml | kubectl apply --server-side --force-conflicts -f - >/dev/null
fi
expect "the operator may get namespace open again" eq "$(can get namespaces/open)" yes
t=$SECONDS
recovered() {
  local end=$((SECONDS + 900))
  while ((SECONDS < end)); do
    if [ "$(j open statefulset/claw '{.spec.template.spec.containers[?(@.name=="openclaw")].env[?(@.name=="EVIDENCE_CHANGE")].value}')" = 1 ]; then return 0; fi
    sleep 5
  done
  return 1
}
expect "open: the pending change is applied by itself" recovered
say "        after $((SECONDS - t)) s"
expect "open: pod is Ready" wait_current open 420
expect "open: init-data-owner is still in the pod" has "$(pod_inits open)" init-data-owner
expect "open: data is readable" marker_kept open

say "5. enforce label added to a namespace that already has an instance"
kubectl label namespace open pod-security.kubernetes.io/enforce=restricted >/dev/null
poke open; sleep 20
expect "open, now restricted: pod is Ready without init-data-owner" wait_current open 420
expect "open, now restricted: init-data-owner is not in the pod" hasnt "$(pod_inits open)" init-data-owner
expect "open, now restricted: data is readable" marker_kept open
state end
say "failed expectations: $fails"
exit "$((fails > 0))"
