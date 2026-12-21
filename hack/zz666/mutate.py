"""Fork-only evidence helper for stubbi/openclaw-operator#666.

Applies one deliberate regression to internal/resources/statefulset.go so the
workflow can show that the new unit tests fail on it. Usage: mutate.py <name>
"""
import re
import sys

P = "internal/resources/statefulset.go"
s = open(P).read()
name = sys.argv[1]

STEP2 = (
    "# Step 2, plugin runtime deps: runs on every start and fails it on error.\n"
    "set -e\n"
    "mkdir -p /data/plugin-runtime-deps/node_modules\n"
    "ln -sfn /app /data/plugin-runtime-deps/node_modules/openclaw`"
)
HEAD = "const pipPluginRuntimeDepsInitScript = `# Step 1, pip: never fails the pod start.\n"


def sub(old, new, count=1):
    global s
    assert s.count(old) == count, f"{name}: expected {count} match(es) of {old!r}, found {s.count(old)}"
    s = s.replace(old, new)


def in_builder(old, new):
    """Replace inside buildPipPluginRuntimeDepsInitContainer only."""
    global s
    m = re.search(r"func buildPipPluginRuntimeDepsInitContainer\(.*?\n}\n", s, re.S)
    assert m, "builder not found"
    body = m.group(0)
    assert body.count(old) == 1, f"{name}: {old!r} not in the builder"
    s = s[: m.start()] + body.replace(old, new) + s[m.end():]


if name == "pip-step-fatal":
    # set -e for the whole script and no fallback: a missing ensurepip fails the start.
    sub(HEAD, HEAD + "set -e\n")
    sub(' || echo "ensurepip unavailable, skipping"', "")
elif name == "link-only-when-ensurepip-runs":
    sub("fi\n" + STEP2, "  mkdir -p /data/plugin-runtime-deps/node_modules\n  ln -sfn /app /data/plugin-runtime-deps/node_modules/openclaw\nfi`")
elif name == "symlink-step-first":
    step1_end = s.index("fi\n" + STEP2)
    step1 = s[s.index(HEAD) + len(HEAD) : step1_end + 3]
    sub(HEAD + step1 + STEP2,
        "const pipPluginRuntimeDepsInitScript = `mkdir -p /data/plugin-runtime-deps/node_modules\n"
        "ln -sfn /app /data/plugin-runtime-deps/node_modules/openclaw\n" + step1.rstrip("\n") + "`")
elif name == "skip-on-pip-version-alone":
    sub("python3 -c '` + pipUpToDateCheck + `' >/dev/null 2>&1 && ", "")
elif name == "check-ignores-versions":
    sub(' or v(version("pip")) < v(ensurepip.version())', "")
elif name == "check-ignores-python-gate":
    sub("sys.version_info < (3, 12) or ", "")
elif name == "no-home":
    in_builder('Env: []corev1.EnvVar{\n\t\t\t{Name: "HOME", Value: "/data"},\n\t\t},\n', "")
elif name == "no-tmp-mount":
    in_builder('\t\t\t{Name: "tmp", MountPath: "/tmp"},\n', "")
elif name == "run-as-non-root-from-pod":
    in_builder("RunAsNonRoot:             Ptr(true),", "RunAsNonRoot:             Ptr(podRunAsNonRoot(instance)),")
elif name == "pull-policy-if-not-present":
    in_builder("ImagePullPolicy:          getPullPolicy(instance),", "ImagePullPolicy:          corev1.PullIfNotPresent,")
else:
    sys.exit(f"unknown mutation {name}")
open(P, "w").write(s)
print(f"applied {name}")
