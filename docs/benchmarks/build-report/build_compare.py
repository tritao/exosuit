#!/usr/bin/env python3
"""Writes build-compare.html: two cold-e2e runs side by side, everything as before → after deltas.

The same time axis for both runs (busy cores by kind of work, the critical chain), stage and step deltas, and every
task matched across the runs by what it works on (configures, haxeon compiles, native builds, each ninja output), so
a change shows up as the tasks it made faster, slower, new or gone.

Usage: build_compare.py <before run> <after run> [--out <html>] [--title <text>]
                        [--drill-before <folder>] [--drill-after <folder>]

Each run's drill folder is the one given, else the one its meta.json names, else none.
"""

from __future__ import annotations

import json
import re
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import build_anatomy  # noqa: E402


def strip_hash(text: str) -> str:
    return re.sub(r"-[0-9a-f]{10}(?=/|$)", "", text)


def summarise(run: Path, drill_arg: str | None = None) -> dict:
    notes: list[str] = []
    drill = build_anatomy.drill_folder(run, drill_arg, notes)
    data = build_anatomy.build_data(run, drill, notes)
    procs = data["procs"]
    rep = json.loads((run / "report.json").read_text(encoding="utf-8"))
    cpu_in_build = [r.get("cpu_in_build_ms", r["cpu_ms"]) for r in rep["processes"]]

    # Tasks across runs: processes keyed by (step, stable label), ninja outputs keyed by (tree, output). Detached
    # processes count too (the resident compiler worker does the compile work of a default build), with their time
    # clipped to the build's end: wall up to the root's end, CPU inside the build's window. A detached task's wall is
    # how long it was alive (a resident worker idles most of it, and waits out the build's exit), not task time: it is
    # marked "detached" and compared by its CPU. Visual Studio's PDB server and telemetry stay out: their lifetime is not
    # work for any task (their CPU is in the CPU by kind).
    tasks: dict = defaultdict(lambda: {"count": 0, "wall": 0.0, "cpu": 0.0, "max": 0.0, "kind": "", "detached": False})
    for i, p in enumerate(procs):
        end = min(p["e"], data["wall"])
        if end <= p["s"] or (p["x"] and p["n"].lower() in ("mspdbsrv.exe", "vctip.exe")):
            continue
        label = build_anatomy.label_of(p)
        if label == p["n"] and p["n"].lower() in ("cl.exe", "ccache.exe", "cmd.exe", "conhost.exe", "link.exe", "lib.exe",
                                                  "rc.exe", "mt.exe", "cvtres.exe", "ninja.exe", "cmake.exe"):
            label = p["n"] + " (all)"
        t = tasks[f"{p['sp'] or p['st']}|{label}"]
        t["count"] += 1; t["wall"] += end - p["s"]; t["cpu"] += cpu_in_build[i]; t["max"] = max(t["max"], end - p["s"]); t["kind"] = p["k"]
        t["detached"] = t["detached"] or bool(p["x"])
    outputs: dict = defaultdict(float)
    for e in data["edges"]:
        outputs[f"{e['t']}|{strip_hash(e['o'])}"] += e["e"] - e["s"]

    chain = []

    def walk(steps, depth, parent):
        for s in steps:
            name = (s.get("wait") or "own time") if s.get("gap") else build_anatomy.label_of(procs[s["i"]])
            group = -1 if s.get("gap") else procs[s["i"]]["g"]
            if s["end"] - s["start"] >= 50:
                chain.append({"d": depth, "s": round(s["start"], 1), "e": round(s["end"], 1), "n": name, "g": group, "p": parent})
            if s.get("steps") and depth < 5:
                walk(s["steps"], depth + 1, name)
    walk(data["critical"], 0, "build")

    by_group = {g["id"]: round(sum(cpu_in_build[k] for k, p in enumerate(procs) if p["g"] == i) / 1000, 2) for i, g in enumerate(data["groups"])}
    dup_ms = sum(sum(x["ms"] for x in v) - max(x["ms"] for x in v) for _, v in data["duplicates"])
    return {
        "summary": data.get("summary"), "notes": data["notes"], "drill": str(drill) if drill else None,
        "name": data["meta"]["name"], "exosuit": data["meta"]["exosuit"], "haxeon": data["meta"]["haxeon"],
        "started": data["meta"]["started"], "wall": data["wall"], "util": data["util"], "bucket": data["bucket"],
        "timelineStart": data["timelineStart"], "cpuByGroup": data["cpuByGroup"], "groups": data["groups"],
        "stages": data["stages"], "steps": data["steps"], "chain": chain,
        "tasks": {k: {kk: (round(vv, 1) if isinstance(vv, float) else vv) for kk, vv in v.items()} for k, v in tasks.items()},
        "outputs": {k: round(v, 1) for k, v in outputs.items()},
        "processes": len(procs), "edges": len(data["edges"]), "cpuByGroupTotal": by_group,
        "duplicates": len(data["duplicates"]), "duplicateMs": round(dup_ms, 1),
        "outside": dict(sorted(data["outside"].items(), key=lambda kv: -kv[1])[:12]),
        "anatomy": str(run / "build-anatomy.html"),
    }


def deltas(b: dict, a: dict, minimum_ms: float = 100.0) -> list[tuple[str, float, float]]:
    rows = []
    for key in set(b) | set(a):
        x, y = b.get(key, 0.0), a.get(key, 0.0)
        if abs(y - x) >= minimum_ms:
            rows.append((key, x, y))
    return sorted(rows, key=lambda r: r[2] - r[1])


def markdown(payload: dict) -> str:
    b, a = payload["before"], payload["after"]
    s = lambda ms: f"{ms / 1000:.2f} s"
    d = lambda x, y: f"{(y - x) / 1000:+.2f} s"
    lines = [f"# {payload['title']}", "",
             f"Before: `{b['name']}` (exosuit {b['exosuit']}, haxeon {b['haxeon']}). After: `{a['name']}` (exosuit {a['exosuit']}, haxeon {a['haxeon']}).", "",
             "| | Before | After | Change |", "|---|---:|---:|---:|",
             f"| Wall clock | {s(b['wall'])} | {s(a['wall'])} | {d(b['wall'], a['wall'])} ({(a['wall'] / b['wall'] - 1) * 100:+.0f}%) |",
             f"| Build CPU | {s(b['util']['build_cpu_ms'])} | {s(a['util']['build_cpu_ms'])} | {d(b['util']['build_cpu_ms'], a['util']['build_cpu_ms'])} |",
             f"| Avg busy cores | {b['util']['avg_build_cores']:.1f} | {a['util']['avg_build_cores']:.1f} | {a['util']['avg_build_cores'] - b['util']['avg_build_cores']:+.1f} |",
             f"| Processes | {b['processes']} | {a['processes']} | {a['processes'] - b['processes']:+d} |",
             f"| Ninja steps | {b['edges']} | {a['edges']} | {a['edges'] - b['edges']:+d} |",
             f"| Duplicate compile time | {s(b['duplicateMs'])} | {s(a['duplicateMs'])} | {d(b['duplicateMs'], a['duplicateMs'])} |"]
    sb, sa = b.get("summary") or {}, a.get("summary") or {}
    if sb and sa:
        for label, key in (("Bootstrap", "bootstrap_ms"), ("App builds (exit wait excluded)", "app_builds_ms"),
                           ("Last haxeon CLI exit (time into the build)", "last_cli_exit_ms"), ("Exit wait after the last CLI", "exit_wait_ms")):
            if sb.get(key) is not None and sa.get(key) is not None:
                lines.append(f"| {label} | {s(sb[key])} | {s(sa[key])} | {d(sb[key], sa[key])} |")
        for app in sorted(set(sb.get("apps", {})) | set(sa.get("apps", {}))):
            x, y = sb.get("apps", {}).get(app, {}).get("wall_ms"), sa.get("apps", {}).get(app, {}).get("wall_ms")
            if x is not None and y is not None:
                lines.append(f"| App {app} (its haxeon CLI) | {s(x)} | {s(y)} | {d(x, y)} |")
    lines += [""]
    for side, run in (("Before", b), ("After", a)):
        if run.get("notes"):
            lines += [f"Notes on the {side.lower()} run's records:", ""] + [f"- {n}" for n in run["notes"]] + [""]
    lines += ["## Stages and steps", "", "A stage ends with its last process other than detached helpers (the resident compiler "
              "worker among them); an exit wait is its own row.", "", "| Stage / step | Before | After | Change |", "|---|---:|---:|---:|"]
    for key in sorted(set(b["stages"]) | set(b["steps"]) | set(a["stages"]) | set(a["steps"]),
                      key=lambda k: (b["stages"].get(k) or b["steps"].get(k) or a["stages"].get(k) or a["steps"].get(k))["start_ms"]):
        x = (b["stages"].get(key) or b["steps"].get(key) or {}).get("wall_ms", 0.0)
        y = (a["stages"].get(key) or a["steps"].get(key) or {}).get("wall_ms", 0.0)
        lines.append(f"| {key} | {s(x)} | {s(y)} | {d(x, y)} |")
    for title, rows in (("Critical chain, before", b["chain"]), ("Critical chain, after", a["chain"])):
        lines += ["", f"## {title}", ""]
        lines += [f"{'  ' * c['d']}- {s(c['e'] - c['s'])} {c['n']} ({c['s'] / 1000:.1f}–{c['e'] / 1000:.1f} s)" for c in rows if c["e"] - c["s"] >= 500]
    detached = {k for r in (b, a) for k, v in r["tasks"].items() if v.get("detached")}
    task = lambda r, field, keep: {k: v[field] for k, v in r["tasks"].items() if (k in detached) == keep}
    cpu = lambda r, k: r["tasks"].get(k, {}).get("cpu", 0.0)
    wall = lambda r, k: r["tasks"].get(k, {}).get("wall", 0.0)
    lines += ["", "## Tasks that changed most (summed wall per task, ≥ 100 ms change)", "",
              "Processes the build waited for. Detached ones (the resident compiler worker) are in the next table.", "",
              "| Step | Task | Before | After | Change | CPU before | CPU after |", "|---|---|---:|---:|---:|---:|---:|"]
    changed = deltas(task(b, "wall", False), task(a, "wall", False))
    for key, x, y in changed[:40] + (changed[-10:] if len(changed) > 40 else []):
        step, label = key.split("|", 1)
        lines.append(f"| {step} | {label} | {s(x)} | {s(y)} | {d(x, y)} | {s(cpu(b, key))} | {s(cpu(a, key))} |")
    changed = deltas(task(b, "cpu", True), task(a, "cpu", True))
    if changed:
        lines += ["", "## Detached processes that changed most (CPU inside the build, ≥ 100 ms change)", "",
                  "A detached process (the resident compiler worker) outlives the step that started it. \"Alive\" is its "
                  "lifetime up to the build's end, idle time and any exit wait included, so it is not time the task took; "
                  "its work is its CPU.", "",
                  "| Step | Task | CPU before | CPU after | Change | Alive before | Alive after |", "|---|---|---:|---:|---:|---:|---:|"]
        for key, x, y in changed[:20]:
            step, label = key.split("|", 1)
            lines.append(f"| {step} | {label} | {s(x)} | {s(y)} | {d(x, y)} | {s(wall(b, key))} | {s(wall(a, key))} |")
    lines += ["", "## Ninja outputs that changed most", "", "| Tree | Output | Before | After | Change |", "|---|---|---:|---:|---:|"]
    for key, x, y in deltas(b["outputs"], a["outputs"], 200)[:30]:
        tree, output = key.split("|", 1)
        lines.append(f"| {tree} | {output.split('/')[-1]} | {s(x)} | {s(y)} | {d(x, y)} |")
    lines += ["", "## CPU by kind of work (seconds)", "", "| Kind | Before | After | Change |", "|---|---:|---:|---:|"]
    for g in b["groups"]:
        x, y = b["cpuByGroupTotal"].get(g["id"], 0), a["cpuByGroupTotal"].get(g["id"], 0)
        lines.append(f"| {g['label']} | {x:.1f} | {y:.1f} | {y - x:+.1f} |")
    return "\n".join(lines) + "\n"


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    before, after = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    arg = lambda name: sys.argv[sys.argv.index(name) + 1] if name in sys.argv else None
    out = Path(arg("--out")) if arg("--out") else after / "build-compare.html"
    title = arg("--title") or "Cold build: before and after"
    payload = {"title": title, "before": summarise(before, arg("--drill-before")), "after": summarise(after, arg("--drill-after"))}
    for side in ("before", "after"):
        for note in payload[side]["notes"]:
            print(f"note ({side}): {note}")
    template = (HERE / "build_compare.template.html").read_text(encoding="utf-8")
    text = template.replace("/*__DATA__*/null", json.dumps(payload, separators=(",", ":")).replace("</", "<\\/"))
    out.write_text(text, encoding="utf-8")
    # The same comparison for reading as text (and for an agent to read): JSON with every number, Markdown with the
    # deltas that matter.
    out.with_suffix(".json").write_text(json.dumps(payload, indent=1), encoding="utf-8")
    out.with_suffix(".md").write_text(markdown(payload), encoding="utf-8")
    print(f"wrote {out} ({out.stat().st_size // 1024} KB): {payload['before']['wall'] / 1000:.1f} s -> {payload['after']['wall'] / 1000:.1f} s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
