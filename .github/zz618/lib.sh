# Fork-only evidence helper, sourced by upgrade.sh and rbac.sh. Not part of any PR.
OPNS=op-system
NODE=${KIND_NODE:?}
GW_TAG=${GW_TAG:?}

say() { echo "$*" | tee -a "$OUT/summary.txt"; }

fails=0
expect() { # <text> <command...>: record PASS or FAIL, never stop
  local text=$1; shift
  if "$@"; then say "  PASS  $text"; else say "  FAIL  $text"; fails=$((fails + 1)); fi
}

j() { kubectl -n "$1" get "$2" -o jsonpath="$3" 2>/dev/null || true; }
pod_uid() { j "$1" pod/claw-0 '{.metadata.uid}'; }
pod_ready() { j "$1" pod/claw-0 '{.status.conditions[?(@.type=="Ready")].status}'; }
sts_inits() { j "$1" statefulset/claw '{.spec.template.spec.initContainers[*].name}'; }
pod_inits() { j "$1" pod/claw-0 '{.spec.initContainers[*].name}'; }
sts_gen() { j "$1" statefulset/claw '{.metadata.generation}'; }
stored_fix() { local v; v=$(j "$1" openclawinstance/claw '{.spec.storage.fixOwnership}'); echo "${v:-unset}"; }
restarts() { j "$1" pod/claw-0 '{.status.containerStatuses[*].restartCount}'; }

new_instance() { # <namespace> [extra storage yaml line]
  kubectl apply -f - <<YAML
apiVersion: openclaw.rocks/v1alpha1
kind: OpenClawInstance
metadata:
  name: claw
  namespace: $1
  annotations:
    openclaw.rocks/skip-backup: "true"
spec:
  image:
    repository: ghcr.io/openclaw/openclaw
    tag: "$GW_TAG"
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
  storage:
    persistence:
      size: 1Gi
YAML
}

# The out-of-band step that the README asks for: give the volume root to the
# gateway UID. Done on the node, as a storage provisioner would.
volume_path() {
  local claim pv
  claim=$(j "$1" pod/claw-0 '{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}')
  pv=$(j "$1" "pvc/$claim" '{.spec.volumeName}')
  [ -n "$pv" ] || return 1
  kubectl get pv "$pv" -o jsonpath='{.spec.hostPath.path}{.spec.local.path}'
}
volume_owner() { docker exec "$NODE" stat -c '%u:%g %a' "$(volume_path "$1")"; }
chown_volume() {
  local p end=$((SECONDS + 180))
  until p=$(volume_path "$1") && [ -n "$p" ] && docker exec "$NODE" test -d "$p"; do
    if ((SECONDS > end)); then echo "no volume in $1"; return 1; fi; sleep 2
  done
  docker exec "$NODE" chown 1000:1000 "$p"
}

wait_ready() { # <namespace> <uid to leave behind or none> <seconds>
  local end=$((SECONDS + $3)) u
  while ((SECONDS < end)); do
    u=$(pod_uid "$1")
    if [ -n "$u" ] && [ "$u" != "$2" ] && [ "$(pod_ready "$1")" = True ]; then return 0; fi
    sleep 3
  done
  return 1
}

# Wait until the pod runs the current template of the StatefulSet and is Ready.
wait_current() { # <namespace> <seconds>
  local end=$((SECONDS + $2)) want have
  while ((SECONDS < end)); do
    want=$(j "$1" statefulset/claw '{.status.updateRevision}')
    have=$(j "$1" pod/claw-0 '{.metadata.labels.controller-revision-hash}')
    if [ -n "$want" ] && [ "$want" = "$have" ] && [ "$(pod_ready "$1")" = True ] &&
      [ "$(sts_gen "$1")" = "$(j "$1" statefulset/claw '{.status.observedGeneration}')" ]; then return 0; fi
    sleep 3
  done
  return 1
}

rejected() { # <namespace> <seconds>: the API server refused the pod
  local end=$((SECONDS + $2))
  while ((SECONDS < end)); do
    if kubectl -n "$1" get events -o json | jq -e '[.items[]|select(.reason=="FailedCreate" and (.message|test("violates PodSecurity")))]|length>0' >/dev/null; then return 0; fi
    sleep 3
  done
  return 1
}
rejection_text() {
  kubectl -n "$1" get events -o json | jq -r '[.items[]|select(.reason=="FailedCreate" and (.message|test("violates PodSecurity")))|.message]|first // "none"' | cut -c1-420
}

in_gw() { local ns=$1; shift; kubectl -n "$ns" exec claw-0 -c openclaw -- "$@"; }
write_marker() { in_gw "$1" sh -c 'echo kept-by-the-volume > /home/openclaw/.openclaw/evidence-marker'; }
marker_kept() { [ "$(in_gw "$1" cat /home/openclaw/.openclaw/evidence-marker 2>/dev/null)" = kept-by-the-volume ]; }
can_write() { in_gw "$1" sh -c 'f=/home/openclaw/.openclaw/evidence-write-$$; echo x > $f && rm $f'; }

has() { case " $1 " in *" $2 "*) return 0 ;; *) return 1 ;; esac; }
hasnt() { ! has "$@"; }
eq() { [ "$1" = "$2" ]; }
ne() { [ "$1" != "$2" ]; }

poke() { kubectl -n "$1" annotate openclawinstance/claw "evidence/poke=$(date +%s%N)" --overwrite >/dev/null; }

operator_ready() { kubectl -n "$OPNS" rollout status deployment --timeout=240s; }

state() { # <label>
  local ns
  for ns in open restricted; do
    say "  [$1] $ns: stored fixOwnership=$(stored_fix "$ns") | StatefulSet init containers: $(sts_inits "$ns")"
    say "  [$1] $ns: pod Ready=$(pod_ready "$ns") restarts=$(restarts "$ns") volume root=$(volume_owner "$ns" 2>/dev/null || echo '?')"
  done
}

dump() {
  local ns
  for ns in open restricted "$OPNS"; do
    kubectl -n "$ns" get pods,statefulsets,pvc -o wide || true
    kubectl -n "$ns" get events --sort-by=.lastTimestamp | tail -40 || true
  done
  kubectl -n open describe pod claw-0 | tail -60 || true
  kubectl -n restricted describe pod claw-0 | tail -60 || true
  for ns in open restricted; do
    kubectl -n "$ns" get openclawinstance claw -o json | jq '.status|{phase,conditions}' || true
    kubectl -n "$ns" logs claw-0 -c openclaw --tail=40 || true
    kubectl -n "$ns" logs claw-0 -c openclaw --previous --tail=40 || true
  done
  kubectl -n "$OPNS" logs deploy/op-openclaw-operator --tail=80 || true
}
