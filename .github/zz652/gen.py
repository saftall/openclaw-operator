"""Build the evidence workflow from the real operatorhub.yaml and ci.yaml.

Every step keeps its real text. Only these things change: the tag is fixed, the
checkout takes this branch, the image lookup is answered by a stub (the package
is private to anonymous readers), and the last step prints instead of submitting.
"""
import copy, pathlib, subprocess, yaml
ROOT = pathlib.Path(__file__).resolve().parents[2]
BASE = "452d88f"
def load(rev, name):
    path = f".github/workflows/{name}"
    text = (ROOT / path).read_text() if rev is None else subprocess.check_output(["git", "show", f"{rev}:{path}"], text=True, cwd=ROOT)
    return yaml.safe_load(text)
CSV = "bundle/manifests/openclaw-operator.v0.9.0.clusterserviceversion.yaml"
STUB = {"name": "Stub the image lookup", "run": """mkdir -p "$RUNNER_TEMP/stub"
cat > "$RUNNER_TEMP/stub/docker" <<'SH'
#!/bin/sh
case "$*" in "buildx imagetools inspect "*) echo '{"digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}' ;; *) exit 9 ;; esac
SH
chmod +x "$RUNNER_TEMP/stub/docker"
"""}
OLD = {"name": "Use the CSV of main", "run": f"git fetch -q --depth 1 origin {{sha}} && git show {{sha}}:{CSV} > {CSV} && git diff --stat"}
def old_csv():
    sha = subprocess.check_output(["git", "rev-parse", BASE], text=True, cwd=ROOT).strip()
    s = dict(OLD); s["run"] = s["run"].replace("{sha}", sha); return s
def release(job, old, title):
    j = copy.deepcopy(load(None, "operatorhub.yaml")["jobs"][job]); j["name"] = title
    out = []
    for s in j["steps"]:
        n = s.get("name", "")
        if n == "Resolve tag":
            a = 'TAG="${{ github.event.inputs.tag || github.ref_name }}"'; assert a in s["run"]
            s["run"] = s["run"].replace(a, 'TAG="v0.40.0"')
        if n == "Checkout": s.pop("with")
        if n == "Prepare bundle":
            if old: out.append(old_csv())
            out.append(STUB); s["run"] = 'export PATH="$RUNNER_TEMP/stub:$PATH"\n' + s["run"]
        if n.startswith("Fork and submit"): s.pop("env"); s["run"] = "echo THE BUNDLE WOULD BE SUBMITTED NOW"
        out.append(s)
    j["steps"] = out; return j
def ci(rev, old, title):
    steps = load(rev, "ci.yaml")["jobs"]["e2e"]["steps"]
    names = [s.get("name", "") for s in steps]
    i = names.index("Run E2E tests")
    keep = [steps[0]] + ([old_csv()] if old else []) + [s for s in steps if s.get("name") == "Create kind cluster"]
    keep += [s for s in steps[i + 1:] if not s.get("name", "").startswith("Dump")]
    return {"name": title, "runs-on": "ubuntu-latest", "steps": keep}
jobs = {
    "submit-fixed": release("submit", False, "submit, fixed CSV"),
    "submit-redhat-fixed": release("submit-redhat", False, "submit-redhat, fixed CSV"),
    "submit-old": release("submit", True, "submit, CSV of main"),
    "submit-redhat-old": release("submit-redhat", True, "submit-redhat, CSV of main"),
    "ci-fixed": ci(None, False, "CI steps, fixed CSV"),
    "ci-old": ci(None, True, "CI steps, CSV of main"),
    "ci-main": ci(BASE, True, "CI steps of main, CSV of main"),
}
for rules in ["csv", "source"]:
    jobs["rbac-" + rules] = {"name": f"operator with the {rules} permissions", "runs-on": "ubuntu-latest", "steps": [
        {"uses": "actions/checkout@v4"},
        {"uses": "helm/kind-action@v1", "with": {"cluster_name": "rbac"}},
        {"name": "Build", "run": "docker build -q -t operator:zz . && kind load docker-image operator:zz --name rbac"},
        {"name": "Run", "run": f"python3 .github/zz652/rbac_run.py {rules}"}]}
wf = {"name": "zz bundle scorecard", "on": {"push": {"branches": ["gen/bundle-scorecard"]}}, "jobs": jobs}
(ROOT / ".github/workflows/zz-gen-652.yaml").write_text(yaml.safe_dump(wf, sort_keys=False, width=1000))
