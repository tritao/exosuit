"""Summarizes live_edits runs: per kind, the median and range of each stage, and the compiler's phases.

    python -I live_edits_summary.py runs/<name>/result/live_edits.json [...]
"""
import json
import re
import statistics
import sys


def phases(record):
    out = {}
    for line in record.get("phase_lines") or []:
        m = re.search(r"driver phases \(ms\): prepare=([\d.]+) compile=([\d.]+) encode=([\d.]+) write=([\d.]+)(?: stamp=([\d.]+))?", line)
        if m:
            out.update(prepare=float(m.group(1)), compile=float(m.group(2)), write=float(m.group(4)),
                       stamp=float(m.group(5) or 0))
        if line.startswith("compiler phases"):
            for key in ("frontend", "typing/lowering", "metadata", "ir-assembly", "incremental-backend", "patch", "abi"):
                m = re.search(r"(?<![\w-])" + re.escape(key) + r"=([\d.]+)", line)
                if m:
                    out[key] = float(m.group(1))
    marks = dict(record.get("marks") or [])
    for label in marks:
        m = re.match(r"detect coalesce=(\d+) scan=(\d+) settle=(\d+)", label)
        if m:
            out.update({"detect: coalesce": float(m.group(1)), "detect: scan": float(m.group(2)),
                        "detect: settle": float(m.group(3))})
    if "client-status" in marks and "edit-execute" in marks:
        out["request"] = marks["client-status"] - marks["edit-execute"]
    # From the stamp (the patch published) to the patch applied: the live host's pickup and the apply.
    if "edit-execute" in marks and "stamp" in out and record.get("save_to_applied_ms") is not None:
        out["pickup+apply"] = record["save_to_applied_ms"] - (marks["edit-execute"] + out["stamp"])
    if "rebuild-returned" in marks and "client-status" in marks:
        out["after-status"] = marks["rebuild-returned"] - marks["client-status"]
    return out


def describe(values):
    values = [v for v in values if v is not None]
    if not values:
        return "-"
    return "%7.0f [%5.0f..%5.0f] n=%d" % (statistics.median(values), min(values), max(values), len(values))


def main():
    records = []
    for path in sys.argv[1:]:
        records += [r for r in json.load(open(path)) if not r.get("warmup")]
    for kind in sorted({r["kind"] for r in records}):
        group = [r for r in records if r["kind"] == kind]
        print("== %s: %d edits, results %s" % (kind, len(group), sorted({r["result"] for r in group})))
        for name, key in (("detect (save->rebuild-started)", "detect_ms"), ("save->patch-applied", "save_to_applied_ms"),
                          ("rebuild total (started->build-ok)", "compile_ms"), ("patch-applied->next frame", "frame_ms"),
                          ("save->visible (snapshot poll)", "visible_ms"), ("build-ok after applied", "build_ok_after_applied_ms")):
            print("  %-36s %s" % (name, describe([r.get(key) for r in group])))
        ph = [phases(r) for r in group]
        for key in ("detect: coalesce", "detect: scan", "detect: settle", "request", "prepare", "compile", "stamp", "write", "frontend", "typing/lowering", "metadata", "ir-assembly",
                    "incremental-backend", "patch", "pickup+apply", "after-status"):
            print("  %-36s %s" % ("  " + key, describe([p.get(key) for p in ph])))


main()
