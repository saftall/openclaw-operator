"""Rewrite the source CSV. argv[1] = main (the CSV of main) or a resource to leave out of the rules."""
import glob, subprocess, sys, yaml
p = glob.glob("bundle/manifests/*.clusterserviceversion.yaml")[0]; what = sys.argv[1]
if what == "fixed": sys.exit()
if what == "main":
    sha = "bbe9dd2f"; full = open(".github/zz683/base").read().strip()
    subprocess.check_call(["git", "fetch", "-q", "--depth", "1", "origin", full])
    open(p, "w").write(subprocess.check_output(["git", "show", f"{full}:{p}"], text=True)); sys.exit()
s = open(p).read(); d = yaml.safe_load(s); spec = d["spec"]["install"]["spec"]; n = 0
for key in ["clusterPermissions", "permissions"]:
    for e in spec[key]:
        for r in e["rules"]:
            if what in r["resources"]: r["resources"].remove(what); n += 1
        e["rules"] = [r for r in e["rules"] if r["resources"]]
assert n, what
class D(yaml.SafeDumper):
    def ignore_aliases(self, data): return True
# prepare-release-bundle.sh edits the text, so keep the shape of the lines it looks for
open(p, "w").write(yaml.dump(d, Dumper=D, sort_keys=False, width=100000)); print("removed", what, n)
