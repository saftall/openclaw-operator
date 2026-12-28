"""Time from pod start to Initialized, with and without the uv and pip bootstraps. Alternates restarts of two instances."""
import json, statistics, subprocess, sys, time
from datetime import datetime
def sh(c):
    r = subprocess.run(["bash", "-o", "pipefail", "-c", c], capture_output=True, text=True)
    if r.returncode: sys.exit(c + "\n" + r.stdout + r.stderr)
    return r.stdout.strip()
def ts(s): return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
sh("docker build -q -t operator:zz . && kind load docker-image operator:zz --name zz")
sh("helm upgrade --install op charts/openclaw-operator -n openclaw-system --create-namespace --set image.repository=operator --set image.tag=zz --set image.pullPolicy=IfNotPresent --wait --timeout=5m")
sh("docker exec zz-control-plane crictl pull ghcr.io/openclaw/openclaw:latest")
print("openclaw", sh("docker exec zz-control-plane crictl inspecti ghcr.io/openclaw/openclaw:latest | jq -r '.status.repoDigests[0]'"), flush=True)
def create(name, deps):
    o = {"apiVersion": "openclaw.rocks/v1alpha1", "kind": "OpenClawInstance", "metadata": {"name": name, "namespace": "default"},
         "spec": {"image": {"repository": "ghcr.io/openclaw/openclaw", "tag": "latest"}, "runtimeDeps": deps}}
    subprocess.run(["kubectl", "apply", "-f", "-"], input=json.dumps(o), text=True, check=True, stdout=subprocess.DEVNULL)
def ready(name, old=None):
    end = time.time() + 400
    while time.time() < end:
        p = json.loads(sh(f"kubectl get pod {name}-0 -o json --ignore-not-found") or "{}")
        c = {x["type"]: x for x in p.get("status", {}).get("conditions", [])}
        if p and p["metadata"]["uid"] != old and c.get("Ready", {}).get("status") == "True":
            init = ts(c["Initialized"]["lastTransitionTime"]) - ts(p["status"]["startTime"])
            each = {s["name"]: ts(s["state"]["terminated"]["finishedAt"]) - ts(s["state"]["terminated"]["startedAt"]) for s in p["status"]["initContainerStatuses"] if "terminated" in s["state"]}
            return p["metadata"]["uid"], init, each
        time.sleep(1)
    sys.exit(f"{name} not ready\n" + sh(f"kubectl describe pod {name}-0 | tail -40"))
create("on", {}); create("off", {"uv": False, "pip": False})
uid = {}
for n in ("on", "off"):
    uid[n], init, each = ready(n); print("first start", n, init, each, flush=True)
print("uv pulls:", sh("kubectl get events -o json | jq -r '.items[]|select((.message//\"\")|test(\"pulled image.*uv\"))|.involvedObject.name+\": \"+.message'"), flush=True)
res = {"on": [], "off": []}
for i in range(12):
    for n in ("on", "off"):
        sh(f"kubectl delete pod {n}-0"); uid[n], init, each = ready(n, uid[n]); res[n].append(init); print("restart", i + 1, n, init, each, flush=True)
for n, v in res.items(): print(f"{n}: median {statistics.median(v)} s, mean {statistics.mean(v):.1f} s, min {min(v)}, max {max(v)}, n={len(v)}")
