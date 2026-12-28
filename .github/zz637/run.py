"""Install one plugin through spec.plugins on kind. Usage: run.py OPERATOR_REF RUNTIME PLUGIN [readonly]"""
import json, os, subprocess, sys, time
ref, runtime, plugin = sys.argv[1:4]; readonly = sys.argv[4:] == ["readonly"]
def sh(c, check=True):
    r = subprocess.run(["bash", "-o", "pipefail", "-c", c], capture_output=True, text=True)
    if check and r.returncode: sys.exit(c + "\n" + r.stdout + r.stderr)
    return r.stdout.strip()
def show(t, s): print(f"--- {t}\n{s}", flush=True)
print("operator", ref, sh(f"git rev-parse --short {ref}^{{commit}}"), "| runtime", runtime, "| plugin", plugin, "| read-only installer", readonly, flush=True)
sh(f"mkdir -p /tmp/op && git archive {ref} | tar -x -C /tmp/op && docker build -q -t operator:zz /tmp/op && kind load docker-image operator:zz --name zz")
sh("helm upgrade --install op /tmp/op/charts/openclaw-operator -n openclaw-system --create-namespace --set image.repository=operator --set image.tag=zz --set image.pullPolicy=IfNotPresent --wait --timeout=5m")
spec = {"image": {"repository": "ghcr.io/openclaw/openclaw", "tag": runtime}, "plugins": [plugin]}
if readonly: spec["pluginInstall"] = {"readOnlyRootFilesystem": True}
open("/tmp/i.json", "w").write(json.dumps({"apiVersion": "openclaw.rocks/v1alpha1", "kind": "OpenClawInstance", "metadata": {"name": "demo", "namespace": "default"}, "spec": spec}))
sh("kubectl apply -f /tmp/i.json")
def pod(): return json.loads(sh("kubectl get pod demo-0 -o json --ignore-not-found", False) or "{}")
def follow(label, uid=None):
    start = time.time()
    while time.time() - start < 600:
        p = pod(); st = p.get("status", {})
        if p and p["metadata"]["uid"] != uid:
            init = next((c for c in st.get("initContainerStatuses", []) if c["name"] == "init-plugins"), {})
            if init.get("restartCount", 0) >= 2:
                show(f"{label}: init-plugins failed, restarts {init['restartCount']}", json.dumps(init.get("lastState")))
                show("log of init-plugins", sh("kubectl logs demo-0 -c init-plugins --previous || kubectl logs demo-0 -c init-plugins", False)); sys.exit(1)
            if any(c["type"] == "Ready" and c["status"] == "True" for c in st.get("conditions", [])):
                t = init["state"]["terminated"]
                show(f"{label}: pod ready after {time.time()-start:.0f}s, init-plugins exit {t['exitCode']}, restarts {init['restartCount']}, {t['startedAt']} to {t['finishedAt']}", sh("kubectl logs demo-0 -c init-plugins --tail=15", False))
                return p["metadata"]["uid"]
        time.sleep(3)
    show("not ready after 600 s", sh("kubectl get pod demo-0 -o jsonpath='{.status}'; kubectl logs demo-0 -c init-plugins --tail=30; kubectl logs demo-0 -c openclaw --tail=40", False)); sys.exit(1)
c = next(c for c in (lambda: [time.sleep(5) or 0 for _ in range(3)] and pod())()["spec"]["initContainers"] if c["name"] == "init-plugins")
show("mounts of init-plugins", " ".join(f"{m['name']}:{m['mountPath']}" for m in c["volumeMounts"]))
uid = follow("first start")
def inspect():
    out = sh("""kubectl exec demo-0 -c openclaw -- openclaw gateway call plugins.inspect --params '{"pluginId":"matrix"}' --json""", False)
    try: p = json.loads(out)["plugin"]; return {k: p.get(k) for k in ["id", "version", "installed", "enabled"]}
    except Exception: return "no answer from plugins.inspect: " + out[-300:]
show("the running gateway says", inspect())
show("list on disk", sh("kubectl exec demo-0 -c openclaw -- openclaw plugins list 2>/dev/null | grep -i matrix | head -5", False))
sh("kubectl delete pod demo-0"); follow("second start", uid); show("the running gateway says", inspect())
