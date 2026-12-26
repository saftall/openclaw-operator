#!/usr/bin/env bash
# Fork-only evidence helper. Not part of any PR.
# Upgrade from the 0.40.0 chart with two running instances, in the given order.
# Usage: upgrade.sh <main|branch> <crds-first|controller-first> <base tree> <new tree> <out> [fix tree]
set -euo pipefail
tree=$1 order=$2 base=$3 new=$4 OUT=$5
mkdir -p "$OUT"; : > "$OUT/summary.txt"
. "$(dirname "$0")/lib.sh"
trap 'rc=$?; dump > "$OUT/dump.txt" 2>&1 || true; exit $rc' EXIT

say "tree=$tree order=$order gateway=$GW_TAG new=$(git -C "$new" rev-parse --short HEAD) base=$(git -C "$base" describe --tags --always)"
kubectl create namespace open
kubectl create namespace restricted
kubectl label namespace restricted pod-security.kubernetes.io/enforce=restricted

say "1. chart 0.40.0, two instances"
helm install op "$base/charts/openclaw-operator" -n "$OPNS" --create-namespace \
  --set image.repository=ghcr.io/evidence/openclaw-operator --set image.tag=base --wait --timeout 4m >/dev/null
for ns in open restricted; do new_instance "$ns"; done
for ns in open restricted; do chown_volume "$ns"; done
for ns in open restricted; do
  if ! wait_ready "$ns" none 240; then
    kubectl -n "$ns" delete pod claw-0 --wait=false; wait_ready "$ns" none 420
  fi
  write_marker "$ns"
done
state 0.40.0
say "        fixOwnership on the 0.40.0 CRD: $(kubectl -n open patch openclawinstance/claw --type merge --dry-run=server -p '{"spec":{"storage":{"fixOwnership":false}}}' 2>&1 | tr '\n' ' ' | cut -c1-240)"

declare -A uid
remember() { for ns in open restricted; do uid[$ns]=$(pod_uid "$ns"); gen[$ns]=$(sts_gen "$ns"); done; }
declare -A gen

step_crds() {
  say "$1. CRDs of the new tree"
  remember
  kubectl apply --server-side --force-conflicts -f "$new/config/crd/bases" >/dev/null
  sleep 5
  for ns in open restricted; do poke "$ns"; done
  sleep 60
}
step_controller() {
  say "$1. chart of the new tree without its CRDs (controller and RBAC)"
  remember
  helm upgrade op "$new/charts/openclaw-operator" -n "$OPNS" --set crds.install=false \
    --set image.repository=ghcr.io/evidence/openclaw-operator --set image.tag=new --wait --timeout 4m >/dev/null
  operator_ready >/dev/null
  sleep 45
}
untouched() { # after a step that must not roll the pods
  for ns in open restricted; do
    expect "$ns: same pod, still Ready, StatefulSet generation unchanged" \
      eq "$(pod_uid "$ns") $(pod_ready "$ns") $(sts_gen "$ns")" "${uid[$ns]} True ${gen[$ns]}"
  done
}
rolled() { # after the controller changed
  expect "open: pod runs the new template and is Ready" wait_current open 420
  expect "open: init-data-owner is in the pod" has "$(pod_inits open)" init-data-owner
  expect "open: data written under 0.40.0 is readable" marker_kept open
  expect "open: volume is writable" can_write open
  if [ "$tree" = main ]; then
    expect "restricted: the API server refuses the new pod (what this PR fixes)" rejected restricted 300
    say "        $(rejection_text restricted)"
    expect "restricted: no Ready pod is left" ne "$(pod_ready restricted)" True
  else
    expect "restricted: pod runs the new template and is Ready" wait_current restricted 420
    expect "restricted: init-data-owner is not in the pod" hasnt "$(pod_inits restricted)" init-data-owner
    expect "restricted: no pod was refused" eq "$(rejection_text restricted)" none
    expect "restricted: data written under 0.40.0 is readable" marker_kept restricted
    expect "restricted: volume is writable" can_write restricted
  fi
}

if [ "$order" = crds-first ]; then
  step_crds 2; state "new CRDs, 0.40.0 controller"; untouched
  if [ "$tree" = branch ]; then
    say "2b. fixOwnership: false on open while the 0.40.0 controller still runs"
    remember
    kubectl -n open patch openclawinstance/claw --type merge -p '{"spec":{"storage":{"fixOwnership":false}}}' >/dev/null
    sleep 30; untouched
    expect "open: the value is stored" eq "$(stored_fix open)" false
    step_controller 3
    expect "open: the value is still stored" eq "$(stored_fix open)" false
    expect "open: pod runs the new template and is Ready" wait_current open 420
    expect "open: init-data-owner never ran" hasnt "$(pod_inits open)" init-data-owner
    kubectl -n open patch openclawinstance/claw --type json -p '[{"op":"remove","path":"/spec/storage/fixOwnership"}]' >/dev/null
    sleep 20
  else
    step_controller 3
  fi
  rolled; state "new CRDs, new controller"
else
  step_controller 2; rolled; state "0.40.0 CRDs, new controller"
  if [ "$tree" = branch ]; then
    step_crds 3; state "new CRDs, new controller"; untouched
  fi
fi

if [ "$tree" = main ]; then
  if [ "$order" = controller-first ]; then step_crds 3; state "new CRDs, new controller"; fi
  fix=$6
  say "4. chart and CRDs of the branch ($(git -C "$fix" rev-parse --short HEAD)) on top of this state"
  say "        restricted: stored fixOwnership before = $(stored_fix restricted)"
  kubectl apply --server-side --force-conflicts -f "$fix/config/crd/bases" >/dev/null
  helm upgrade op "$fix/charts/openclaw-operator" -n "$OPNS" --set crds.install=false \
    --set image.repository=ghcr.io/evidence/openclaw-operator --set image.tag=fix --wait --timeout 4m >/dev/null
  operator_ready >/dev/null; sleep 45
  say "        restricted: stored fixOwnership after = $(stored_fix restricted)"
  if [ "$(stored_fix restricted)" = true ]; then
    expect "restricted: a stored true keeps init-data-owner" has "$(sts_inits restricted)" init-data-owner
    kubectl -n restricted patch openclawinstance/claw --type json -p '[{"op":"remove","path":"/spec/storage/fixOwnership"}]' >/dev/null
    say "        restricted: removed the stored value"; sleep 20
  fi
  expect "restricted: pod is Ready again" wait_current restricted 600
  expect "restricted: init-data-owner is not in the pod" hasnt "$(pod_inits restricted)" init-data-owner
  expect "restricted: data written under 0.40.0 is readable" marker_kept restricted
  expect "restricted: volume is writable" can_write restricted
  state end
  say "failed expectations: $fails"; exit "$((fails > 0))"
fi

say "4. delete the pods"
for ns in open restricted; do
  u=$(pod_uid "$ns"); kubectl -n "$ns" delete pod claw-0 --wait=false >/dev/null
  expect "$ns: a new pod is Ready" wait_ready "$ns" "$u" 420
  expect "$ns: data is readable" marker_kept "$ns"
  expect "$ns: volume is writable" can_write "$ns"
done

say "5. explicit values"
set_fix() { kubectl -n "$1" patch openclawinstance/claw --type merge -p "{\"spec\":{\"storage\":{\"fixOwnership\":$2}}}" >/dev/null; }
settle() { sleep 20; }
set_fix open false; set_fix restricted false; settle
for ns in open restricted; do
  expect "$ns false: stored value is false" eq "$(stored_fix "$ns")" false
  expect "$ns false: pod is Ready" wait_current "$ns" 420
  expect "$ns false: init-data-owner is not in the pod" hasnt "$(pod_inits "$ns")" init-data-owner
done
set_fix open true; set_fix restricted true; settle
expect "open true: stored value is true" eq "$(stored_fix open)" true
expect "open true: pod is Ready" wait_current open 420
expect "open true: init-data-owner is in the pod" has "$(pod_inits open)" init-data-owner
expect "restricted true: stored value is true" eq "$(stored_fix restricted)" true
expect "restricted true: init-data-owner is in the StatefulSet" has "$(sts_inits restricted)" init-data-owner
expect "restricted true: the API server refuses the pod and says why" rejected restricted 300
say "        $(rejection_text restricted)"
say "        instance: $(kubectl -n restricted get openclawinstance claw -o json | jq -c '{phase:.status.phase,ready:(.status.conditions//[]|map(select(.type=="Ready"))|first|{status,reason,message})}' | cut -c1-400)"
kubectl -n restricted patch openclawinstance/claw --type json -p '[{"op":"remove","path":"/spec/storage/fixOwnership"}]' >/dev/null
settle
expect "restricted back to unset: stored value is unset" eq "$(stored_fix restricted)" unset
expect "restricted back to unset: pod is Ready again" wait_current restricted 420
expect "restricted back to unset: data is readable" marker_kept restricted
state end
say "failed expectations: $fails"
exit "$((fails > 0))"
