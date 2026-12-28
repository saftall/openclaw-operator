"""Print govulncheck findings by level. Usage: vuln.py < json"""
import json, sys
dec, s, i, best, summary = json.JSONDecoder(), sys.stdin.read(), 0, {}, {}
while i < len(s):
    while i < len(s) and s[i].isspace(): i += 1
    if i >= len(s): break
    o, i = dec.raw_decode(s, i)
    if "config" in o: c = o["config"]; print("govulncheck", c.get("scanner_version"), "| go", c.get("go_version"), "| db", c.get("db_last_modified"))
    if "osv" in o: summary[o["osv"]["id"]] = o["osv"].get("summary", "")
    if "finding" in o:
        f = o["finding"]; t = f["trace"][0]
        level = 3 if t.get("function") else 2 if t.get("package") else 1
        key = (f["osv"], t["module"])
        if level > best.get(key, (0,))[0]: best[key] = (level, t.get("version", ""), f.get("fixed_version", ""), ".".join(x for x in [t.get("receiver"), t.get("function")] if x))
for lv, name in ((3, "called"), (2, "imported"), (1, "required")):
    rows = [(k, v) for k, v in sorted(best.items()) if v[0] == lv]
    print(f"{name}: {len(rows)}")
    for (osv, mod), v in rows: print(f"  {osv} {mod} {v[1]} fixed {v[2]} {v[3]} | {summary.get(osv, '')}")
