"""Start the operator the way the bundle describes it: its CRDs, deployment and permissions.

argv[1] = csv: the rules of the bundle. argv[1] = source: config/rbac/role.yaml instead (control).
"""
import collections, glob, json, re, subprocess, sys, time, yaml
which = sys.argv[1]
csv = yaml.safe_load(open(glob.glob("bundle/manifests/*.clusterserviceversion.yaml")[0]))
spec = csv["spec"]["install"]["spec"]
perm = spec["clusterPermissions"][0]; sa = perm["serviceAccountName"]
rules = list(perm["rules"])
if which == "source":
    lease = [r for r in rules if "coordination.k8s.io" in r["apiGroups"]]
    rules = yaml.safe_load(open("config/rbac/role.yaml"))["rules"] + lease
dep = spec["deployments"][0]; pod = dep["spec"]["template"]["spec"]
pod["containers"][0].update(image="operator:zz", imagePullPolicy="Never")
NS = "operators"
def k(*a, inp=None, check=True):
    r = subprocess.run(["kubectl", *a], input=inp, capture_output=True, text=True)
    if check and r.returncode: sys.exit(r.stderr)
    return r.stdout
def apply(docs): k("apply", "--server-side", "-f", "-", inp=yaml.safe_dump_all(docs))
k("create", "namespace", NS)
for f in glob.glob("bundle/manifests/openclaw.rocks_*.yaml"): k("apply", "--server-side", "-f", f)
apply([
    {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": sa, "namespace": NS}},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRole", "metadata": {"name": "op"}, "rules": rules},
    {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "ClusterRoleBinding", "metadata": {"name": "op"},
     "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "op"},
     "subjects": [{"kind": "ServiceAccount", "name": sa, "namespace": NS}]},
    {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": dep["name"], "namespace": NS}, "spec": dep["spec"]},
])
apply([{"apiVersion": "openclaw.rocks/v1alpha1", "kind": "OpenClawInstance", "metadata": {"name": "demo", "namespace": "default"}, "spec": {}}])
start = time.time(); limit = 330 if which == "csv" else 180; seen = None
while time.time() - start < limit:
    pods = json.loads(k("get", "pods", "-n", NS, "-o", "json"))["items"]
    cs = [c for p in pods for c in p["status"].get("containerStatuses", [])]
    sts = k("get", "sts", "-n", "default", "-o", "name").split()
    phase = k("get", "openclawinstance", "demo", "-n", "default", "-o", "jsonpath={.status.phase}")
    now = (tuple((c["ready"], c["restartCount"], next(iter(c["state"]), None)) for c in cs), tuple(sts), phase)
    if now != seen: print(f"{time.time()-start:5.0f}s ready/restarts/state={list(now[0])} statefulsets={list(now[1])} phase={phase!r}", flush=True); seen = now
    if which == "source" and sts and time.time() - start > 60: break
    if which == "csv" and cs and cs[0]["restartCount"] >= 2: break
    time.sleep(3)
logs = k("logs", "-n", NS, "deploy/" + dep["name"], "--tail=-1", check=False) + k("logs", "-n", NS, "deploy/" + dep["name"], "--tail=-1", "--previous", check=False)
c = collections.Counter(m for m in re.findall(r'cannot \w+ resource \\*"[\w.]+\\*" in API group \\*"[\w.]*\\*"', logs))
print("refused requests in the log:"); [print("  ", n, x.replace("\\", "")) for x, n in c.most_common()]
print("last error lines:"); [print("  ", l[:400]) for l in [l for l in logs.splitlines() if "ERROR" in l or '"error"' in l or "problem running" in l][-6:]]
