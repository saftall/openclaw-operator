"""Fork-only evidence helper for stubbi/openclaw-operator#666.

Compares StatefulSets rendered at main and at the branch for several instance
shapes. Expected: init-pip and init-plugin-runtime-deps are replaced by one
init-pip-plugin-runtime-deps container at init-pip's position, everything else
in the StatefulSet is byte-identical, and the merged container has the image,
pull policy, env, mounts, resources, termination settings and security context
of the former containers.
"""
import copy
import json
import os
import sys

OLD, NEW = sys.argv[1], sys.argv[2]
PIP, PRD, MERGED = "init-pip", "init-plugin-runtime-deps", "init-pip-plugin-runtime-deps"
PLACEHOLDER = {"name": "placeholder"}


def ics(sts):
    return sts["spec"]["template"]["spec"].get("initContainers", [])


def by_name(cs, name):
    for c in cs:
        if c["name"] == name:
            return c
    return None


def mount_set(c):
    return {json.dumps(m, sort_keys=True) for m in c.get("volumeMounts", [])}


def sc_diff(a, b):
    a, b = a or {}, b or {}
    return {k: (a.get(k), b.get(k)) for k in sorted(set(a) | set(b)) if a.get(k) != b.get(k)}


names = sorted(os.listdir(NEW))
assert sorted(os.listdir(OLD)) == names, "shape lists differ"
bad = []
rows = []
for n in names:
    shape = n[: -len(".json")]
    old = json.load(open(os.path.join(OLD, n)))
    new = json.load(open(os.path.join(NEW, n)))
    o_ic, n_ic = ics(old), ics(new)
    pip, prd, merged = by_name(o_ic, PIP), by_name(o_ic, PRD), by_name(n_ic, MERGED)
    problems = []
    if pip is None or prd is None or merged is None:
        problems.append("container missing")
        rows.append((shape, problems, {}))
        bad.append(shape)
        continue
    o_names = [c["name"] for c in o_ic]
    n_names = [c["name"] for c in n_ic]
    if o_names.index(PRD) != o_names.index(PIP) + 1:
        problems.append("old order unexpected")
    expected_names = [MERGED if x == PIP else x for x in o_names if x != PRD]
    if n_names != expected_names:
        problems.append(f"order {n_names} != {expected_names}")
    if PIP in n_names or PRD in n_names:
        problems.append("old container still rendered")

    # Everything except the two/one helper container must be identical.
    o_rest, n_rest = copy.deepcopy(old), copy.deepcopy(new)
    ics(o_rest)[o_names.index(PIP)] = PLACEHOLDER
    del ics(o_rest)[o_names.index(PRD)]
    ics(n_rest)[n_names.index(MERGED)] = PLACEHOLDER
    rest_identical = o_rest == n_rest
    if not rest_identical:
        problems.append("rest of the StatefulSet differs")

    facts = {}
    for field in ["image", "imagePullPolicy", "resources", "terminationMessagePath", "terminationMessagePolicy"]:
        same = merged.get(field) == pip.get(field) == prd.get(field)
        facts[field] = "same as both" if same else f"DIFF merged={merged.get(field)} pip={pip.get(field)} prd={prd.get(field)}"
        if not same:
            problems.append(field)
    facts["env"] = "same as init-pip" if merged.get("env") == pip.get("env") else "DIFF"
    if merged.get("env") != pip.get("env"):
        problems.append("env")
    m_mounts, p_mounts, r_mounts = mount_set(merged), mount_set(pip), mount_set(prd)
    facts["mounts"] = (
        "same as init-pip, superset of init-plugin-runtime-deps"
        if m_mounts == p_mounts and r_mounts <= m_mounts and m_mounts == (p_mounts | r_mounts)
        else "DIFF"
    )
    if facts["mounts"] == "DIFF":
        problems.append("mounts")
    facts["securityContext vs init-pip"] = sc_diff(pip.get("securityContext"), merged.get("securityContext")) or "identical"
    if facts["securityContext vs init-pip"] != "identical":
        problems.append("securityContext differs from init-pip")
    facts["securityContext vs init-plugin-runtime-deps"] = (
        sc_diff(prd.get("securityContext"), merged.get("securityContext")) or "identical"
    )
    facts["command"] = merged["command"][:2]
    rows.append((shape, problems, facts))
    if problems:
        bad.append(shape)

for shape, problems, facts in rows:
    print(f"== {shape}: {'OK' if not problems else 'PROBLEMS ' + str(problems)}")
    for k, v in facts.items():
        print(f"   {k}: {v}")
print("RESULT:", "OK" if not bad else f"FAIL {bad}")
sys.exit(1 if bad else 0)
