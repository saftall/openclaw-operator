"""Fork-only evidence helper for stubbi/openclaw-operator#666.

Reads the pod JSON files measure.sh wrote and prints, per start, the init
container timestamps (1 s resolution) and these spans:
  window: from init-uv finishedAt to init-tmp-dir startedAt. It contains
          init-pip + init-plugin-runtime-deps on main and
          init-pip-plugin-runtime-deps on the branch, with the gaps around them.
  helpers: sum of the helpers' own run times (finishedAt - startedAt).
  inits: first init container startedAt to last init container finishedAt.
  ready: pod creationTimestamp to the Ready condition.
"""
import glob
import json
import os
import statistics
import sys
from datetime import datetime

out = sys.argv[1]


def ts(s):
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ")


rows = []
for path in sorted(glob.glob(os.path.join(out, "*.json"))):
    label = os.path.basename(path)[:-5]
    pod = json.load(open(path))
    st = pod["status"]
    inits = []
    for cs in st.get("initContainerStatuses", []):
        t = cs.get("state", {}).get("terminated")
        if t:
            inits.append((cs["name"], ts(t["startedAt"]), ts(t["finishedAt"])))
    by = {n: (s, f) for n, s, f in inits}
    helpers = [n for n in by if n in ("init-pip", "init-plugin-runtime-deps", "init-pip-plugin-runtime-deps")]
    window = (by["init-tmp-dir"][0] - by["init-uv"][1]).total_seconds()
    helper_run = sum((by[n][1] - by[n][0]).total_seconds() for n in helpers)
    first = min(s for _, s, _ in inits)
    last = max(f for _, _, f in inits)
    created = ts(pod["metadata"]["creationTimestamp"])
    ready = None
    for c in st.get("conditions", []):
        if c["type"] == "Ready" and c["status"] == "True":
            ready = (ts(c["lastTransitionTime"]) - created).total_seconds()
    image_id = next((c.get("imageID", "") for c in st.get("containerStatuses", []) if c["name"] == "openclaw"), "")
    rows.append({
        "label": label,
        "helpers": helpers,
        "window": window,
        "helper_run": helper_run,
        "inits": (last - first).total_seconds(),
        "ready": ready,
        "detail": " ".join(f"{n}[{s:%H:%M:%S}-{f:%H:%M:%S}]" for n, s, f in inits),
        "image": image_id.split("@")[-1][:19],
        "node": pod["spec"].get("nodeName", ""),
    })

print("| start | helpers | window (s) | helper run (s) | all inits (s) | created to Ready (s) |")
print("|---|---|---|---|---|---|")
for r in rows:
    print(f"| {r['label']} | {' + '.join(r['helpers'])} | {r['window']:.0f} | {r['helper_run']:.0f} | {r['inits']:.0f} | {r['ready']} |")
print()
for tree in ("main", "branch", "xmain", "xbranch"):
    # Start 00 is the fresh volume (main) or the operator upgrade roll (branch).
    rs = [r for r in rows if r["label"].startswith(tree + "-") and not r["label"].endswith("-00")]
    if not rs:
        continue
    for key in ("window", "helper_run", "inits", "ready"):
        vals = [r[key] for r in rs if r[key] is not None]
        print(f"{tree} restarts 01..: {key}: values {sorted(vals)}, median {statistics.median(vals)}, min {min(vals)}, max {max(vals)}")
print()
for r in rows:
    print(f"{r['label']}: image {r['image']} node {r['node']}: {r['detail']}")
