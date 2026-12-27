#!/usr/bin/env bash
# Fork evidence only. usage: run.sh CASE   (cluster exists, operator of /tmp/tree is deployed)
set -euo pipefail
case_name=$1
here=$(cd "$(dirname "$0")" && pwd)
ns=openclaw-operator-system
deploy=deployment/openclaw-operator-controller-manager
work=$(mktemp -d)

use_fake_github() {
  local gateway
  gateway=$(docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | tr ' ' '\n' | grep -m1 '\.')
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -keyout "$work/key.pem" -out "$work/ca.pem" \
    -subj /CN=api.github.com -addext 'subjectAltName=DNS:api.github.com' 2>/dev/null
  kubectl create configmap fake-github-ca -n $ns --from-file=ca.pem="$work/ca.pem"
  kubectl patch $deploy -n $ns --type=strategic -p "{\"spec\":{\"template\":{\"spec\":{
    \"hostAliases\":[{\"ip\":\"$gateway\",\"hostnames\":[\"api.github.com\"]}],
    \"volumes\":[{\"name\":\"fake-ca\",\"configMap\":{\"name\":\"fake-github-ca\"}}],
    \"containers\":[{\"name\":\"manager\",\"env\":[{\"name\":\"SSL_CERT_FILE\",\"value\":\"/fake-ca/ca.pem\"}],
      \"volumeMounts\":[{\"name\":\"fake-ca\",\"mountPath\":\"/fake-ca\"}]}]}}}}"
}

start_fake() { # refusals
  if [ -n "${fake_pid:-}" ]; then sudo pkill -f "$here/fake_github.py" || true; sleep 1; fi
  : > "$work/requests"
  sudo python3 "$here/fake_github.py" "$work/ca.pem" "$work/key.pem" /tmp/tree "$1" "$work/requests" &
  fake_pid=$!
  sleep 1
}

spec() { # focus; prints the output, returns the exit code of go test
  # A new operator process has no cached packs.
  kubectl rollout restart $deploy -n $ns >/dev/null
  kubectl rollout status $deploy -n $ns --timeout=180s
  local rc=0
  (cd /tmp/tree && go test ./test/e2e/ -run '^TestE2E$' -v -count=1 -timeout 15m -ginkgo.no-color -ginkgo.focus="$1") > "$work/spec.log" 2>&1 || rc=$?
  cat "$work/spec.log"
  kubectl logs -n $ns $deploy --tail=-1 > "$work/operator.log" || true
  echo "=== $case_name | $1 | exit code $rc"
  {
    echo "### $case_name: $1 (exit $rc)"; echo '```'
    grep -E '^(Ran|FAIL!|SUCCESS!)|SkillPacksReady=|warning event .*SkillPack|\[FAILED\]|unexpected status|to have key|^ *skill packs should' "$work/spec.log" | sort -u | cut -c1-420 || true
    if [ -s "$work/requests" ]; then echo "requests to the stand-in: $(wc -l < "$work/requests") ($(cut -d' ' -f2 "$work/requests" | sort | uniq -c | tr '\n' ' '))"; fi
    echo "operator log lines about a failed pack: $(grep -c 'Failed to resolve' "$work/operator.log" || true)"
    grep -m1 -oE '"githubResponse": \{[^}]*\}' "$work/operator.log" || true
    echo '```'
  } | tee -a "$GITHUB_STEP_SUMMARY"
  return $rc
}

root='Skill Pack Resolution'
workspace='Additional Workspace Skills'

echo "anonymous GitHub quota of this runner: $(curl -s https://api.github.com/rate_limit | python3 -c 'import json,sys; c=json.load(sys.stdin)["resources"]["core"]; print("used", c["used"], "of", c["limit"])')" | tee -a "$GITHUB_STEP_SUMMARY"

case "$case_name" in
  default-anonymous) # nothing set: the fixture constant, no token, the real GitHub
    for focus in "$root" "$workspace"; do
      # The runner may have no requests left, which is what the message is for.
      spec "$focus" || grep -q 'SkillPacksReady=False .*(GitHub API rate limit exhausted)' "$work/spec.log"
    done ;;
  token) # the step of ci.yaml, against the real GitHub: whose quota is used?
    python3 - > "$work/step.sh" <<'PY'
import yaml
steps = yaml.safe_load(open("/tmp/tree/.github/workflows/ci.yaml"))["jobs"]["e2e"]["steps"]
print(next(s["run"] for s in steps if "read-only GitHub token" in s.get("name", "")))
PY
    cat "$work/step.sh"; bash -e "$work/step.sh"
    used() { curl -s "$@" https://api.github.com/rate_limit | python3 -c 'import json,sys; c=json.load(sys.stdin)["resources"]["core"]; print(c["used"], "of", c["limit"])'; }
    export E2E_SKILL_PACK_REPO=$GITHUB_REPOSITORY E2E_SKILL_PACK_REF=$GITHUB_SHA
    before=$(used -H "Authorization: Bearer $GITHUB_TOKEN"); before_anonymous=$(used)
    spec "$root"
    echo "token quota used: $before, then $(used -H "Authorization: Bearer $GITHUB_TOKEN"); anonymous: $before_anonymous, then $(used)" | tee -a "$GITHUB_STEP_SUMMARY" ;;
  bad-ref) # a branch is not accepted
    export E2E_SKILL_PACK_REPO=$GITHUB_REPOSITORY E2E_SKILL_PACK_REF=main
    if spec "$root"; then exit 1; fi
    grep -q 'is not a full commit SHA' "$work/spec.log" ;;
  refused|refused-main|refused-volatile)
    use_fake_github
    for focus in "$root" "$workspace"; do
      start_fake -1
      if spec "$focus"; then echo "expected a failure"; exit 1; fi
      if [ "$case_name" = refused ]; then
        grep -q 'SkillPacksReady=False ResolutionFailed: .*unexpected status 403 .*(GitHub API rate limit exhausted)' "$work/spec.log"
        grep -q 'warning event .*SkillPackResolutionFailed' "$work/spec.log"
        grep -q '"X-GitHub-Request-Id": *"FAKE:' "$work/operator.log"
      fi
    done ;;
  delayed|delayed-main)
    use_fake_github
    result=0
    for focus in "$root" "$workspace"; do
      start_fake 4
      spec "$focus" || result=1
    done
    if [ "$case_name" = delayed ]; then test $result = 0; else echo "result on main: $result"; fi ;;
esac
