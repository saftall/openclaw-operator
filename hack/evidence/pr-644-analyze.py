#!/usr/bin/env python3
"""Helpers for hack/evidence/pr-644.sh (fork-only evidence harness).

batches PROBE_LOG
    Prints "<count> <last_epoch> <interval_s>" for the OTLP batches the probe
    saw arrive (increases of the collector's accepted metric points).

report --label L --deleted TS --gone TS --uid UID --prefix P
    Prints a Markdown section with the shutdown timeline of one pod, from
    P.otlp-probe.log (optional), P.openclaw.log, P.otel-collector.log (all
    followed with `kubectl logs -f --timestamps`) and P.watch.json (a
    `kubectl get pod -w --output-watch-events -o json` stream).
"""
import argparse
import json
import re
from datetime import datetime, timezone

TS_RE = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?Z$")
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
ACC = re.compile(r"collector_accepted_points=(\d+|unreachable)")
GATEWAY_RE = re.compile(
    r"(?i)(\[shutdown\]|plugin-services|sigterm|signal|diagnostics-otel|otlp|:4318|econnrefused|export)"
)
COLLECTOR_RE = re.compile(r"(?i)(received signal|shutdown|stopping|error|everything is ready)")


def parse_ts(s):
    m = TS_RE.match(s)
    if not m:
        return None
    frac = (m.group(2) or "0")[:6].ljust(6, "0")
    return datetime.strptime(m.group(1) + "." + frac, "%Y-%m-%dT%H:%M:%S.%f").replace(tzinfo=timezone.utc)


def read_log(path):
    rows = []
    try:
        with open(path, errors="replace") as f:
            for line in f:
                head, _, rest = line.rstrip("\n").partition(" ")
                t = parse_ts(head)
                if t is not None:
                    rows.append((t, ANSI.sub("", rest)))
    except FileNotFoundError:
        pass
    return rows


def batches(rows):
    """(time, points added) for every increase of the accepted counter."""
    out, prev = [], None
    for t, line in rows:
        m = ACC.search(line)
        if not m or not m.group(1).isdigit():
            continue
        n = int(m.group(1))
        if prev is not None and n > prev:
            out.append((t, n - prev))
        prev = n
    return out


def watch_objects(path, uid):
    objs = []
    try:
        data = open(path, errors="replace").read()
    except FileNotFoundError:
        return objs
    dec = json.JSONDecoder()
    i = 0
    while i < len(data):
        while i < len(data) and data[i].isspace():
            i += 1
        if i >= len(data):
            break
        try:
            obj, i = dec.raw_decode(data, i)
        except ValueError:
            break
        o = obj.get("object", obj)
        if o.get("metadata", {}).get("uid") == uid:
            objs.append(o)
    return objs


def fmt_off(t, ref):
    return "%+8.3fs" % (t - ref).total_seconds()


def cmd_batches(args):
    b = batches(read_log(args.log))
    if not b:
        print("0 0 0")
        return
    interval = (b[-1][0] - b[-2][0]).total_seconds() if len(b) > 1 else 0
    print("%d %.3f %.3f" % (len(b), b[-1][0].timestamp(), interval))


def cmd_report(args):
    deleted, gone = parse_ts(args.deleted), parse_ts(args.gone)
    probe = read_log(args.prefix + ".otlp-probe.log")
    gateway = read_log(args.prefix + ".openclaw.log")
    collector = read_log(args.prefix + ".otel-collector.log")
    out = []
    out.append("")
    out.append("**%s**: `kubectl delete pod` at %s UTC (t = 0); pod gone after **%.1f s**."
               % (args.label, deleted.strftime("%H:%M:%S.%f")[:-3], (gone - deleted).total_seconds()))

    if probe:
        before = batches([r for r in probe if r[0] < deleted])
        if before:
            gaps = ["%.1f" % (b[0] - a[0]).total_seconds() for a, b in zip(before, before[1:])]
            out.append("")
            out.append("Periodic batches before the delete: %d (%s), gaps %s s; last one at %s."
                       % (len(before), ", ".join("+%d points" % n for _, n in before),
                          ", ".join(gaps) or "-", fmt_off(before[-1][0], deleted).strip()))
        term = next((t for t, line in probe if "probe: SIGTERM" in line), None)
        after = [b for b in batches(probe) if term and b[0] >= term]
        out.append("")
        if term is None:
            out.append("The probe log has no SIGTERM line.")
        elif after:
            out.append("**Batch accepted after SIGTERM:** %s (+%d points), %.3f s after the probe got SIGTERM."
                       % (fmt_off(after[0][0], deleted).strip(), after[0][1], (after[0][0] - term).total_seconds()))
        else:
            out.append("**No batch accepted after SIGTERM.**")

    timeline = []
    for t, line in probe:
        if t >= deleted:
            timeline.append((t, "probe", line))
    for t, line in gateway:
        if t >= deleted and GATEWAY_RE.search(line):
            timeline.append((t, "gateway", line))
    for t, line in collector:
        if t >= deleted and COLLECTOR_RE.search(line):
            timeline.append((t, "collector", line))
    timeline.sort(key=lambda r: r[0])
    out.append("")
    out.append("```text")
    for t, src, line in timeline[:60]:
        out.append("%s  %-9s %s" % (fmt_off(t, deleted), src, line[:220]))
    if len(timeline) > 60:
        out.append("... %d more lines in the artifact" % (len(timeline) - 60))
    out.append("```")

    objs = watch_objects(args.prefix + ".watch.json", args.uid)
    if objs:
        last = objs[-1]
        st = last.get("status", {})
        rows = []
        for kind, key in (("init", "initContainerStatuses"), ("container", "containerStatuses")):
            for cs in st.get(key) or []:
                term = (cs.get("state") or {}).get("terminated") or (cs.get("lastState") or {}).get("terminated")
                if not term or not term.get("finishedAt"):
                    continue
                fin = parse_ts(term["finishedAt"])
                if fin is None or fin < deleted.replace(microsecond=0):
                    continue
                rows.append((fin, "%s %s: finished at %s (exit %s, %s)"
                             % (kind, cs["name"], fin.strftime("%H:%M:%S"), term.get("exitCode"), term.get("reason"))))
        if rows:
            out.append("")
            out.append("Container ends from the last pod status (1 s resolution; delete at %s):" % deleted.strftime("%H:%M:%S.%f")[:-3])
            out.append("")
            out.append("```text")
            for _, r in sorted(rows):
                out.append(r)
            out.append("```")
    print("\n".join(out))


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("batches")
    b.add_argument("log")
    r = sub.add_parser("report")
    for a in ("--label", "--deleted", "--gone", "--uid", "--prefix"):
        r.add_argument(a, required=True)
    args = p.parse_args()
    {"batches": cmd_batches, "report": cmd_report}[args.cmd](args)


if __name__ == "__main__":
    main()
