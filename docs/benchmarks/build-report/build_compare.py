#!/usr/bin/env python3
"""Writes build-compare.html: two cold-e2e runs side by side, everything as before → after deltas.

The same time axis for both runs (busy cores by kind of work, the critical chain), stage and step deltas, and every
task matched across the runs by what it works on (configures, haxeon compiles, native builds, each ninja output), so
a change shows up as the tasks it made faster, slower, new or gone.

Usage: build_compare.py <before run> <after run> [--out <html>] [--title <text>]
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


def summarise(run: Path) -> dict:
    drill = run.parent / "drill" if run.name == "cold-20261130b" else (run / "drill")
    data = build_anatomy.build_data(run, drill if drill.exists() else None)
    procs = data["procs"]

    # Tasks across runs: processes keyed by (step, stable label), ninja outputs keyed by (tree, output).
    tasks: dict = defaultdict(lambda: {"count": 0, "wall": 0.0, "cpu": 0.0, "max": 0.0, "kind": ""})
    for p in procs:
        if p["x"] or p["e"] <= p["s"]:
            continue
        label = build_anatomy.label_of(p)
        if label == p["n"] and p["n"].lower() in ("cl.exe", "ccache.exe", "cmd.exe", "conhost.exe", "link.exe", "lib.exe",
                                                  "rc.exe", "mt.exe", "cvtres.exe", "ninja.exe", "cmake.exe"):
            label = p["n"] + " (all)"
        t = tasks[f"{p['sp'] or p['st']}|{label}"]
        t["count"] += 1; t["wall"] += p["e"] - p["s"]; t["cpu"] += p["c"]; t["max"] = max(t["max"], p["e"] - p["s"]); t["kind"] = p["k"]
    outputs: dict = defaultdict(float)
    for e in data["edges"]:
        outputs[f"{e['t']}|{strip_hash(e['o'])}"] += e["e"] - e["s"]

    chain = []

    def walk(steps, depth, parent):
        for s in steps:
            name = "own time" if s.get("gap") else build_anatomy.label_of(procs[s["i"]])
            group = -1 if s.get("gap") else procs[s["i"]]["g"]
            if s["end"] - s["start"] >= 50:
                chain.append({"d": depth, "s": round(s["start"], 1), "e": round(s["end"], 1), "n": name, "g": group, "p": parent})
            if s.get("steps") and depth < 5:
                walk(s["steps"], depth + 1, name)
    walk(data["critical"], 0, "build")

    by_group = {g["id"]: round(sum(p["c"] for p in procs if p["g"] == i) / 1000, 2) for i, g in enumerate(data["groups"])}
    dup_ms = sum(sum(x["ms"] for x in v) - max(x["ms"] for x in v) for _, v in data["duplicates"])
    return {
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
             f"| Duplicate compile time | {s(b['duplicateMs'])} | {s(a['duplicateMs'])} | {d(b['duplicateMs'], a['duplicateMs'])} |", "",
             "## Stages and steps", "", "| Stage / step | Before | After | Change |", "|---|---:|---:|---:|"]
    for key in sorted(set(b["stages"]) | set(b["steps"]) | set(a["stages"]) | set(a["steps"]),
                      key=lambda k: (b["stages"].get(k) or b["steps"].get(k) or a["stages"].get(k) or a["steps"].get(k))["start_ms"]):
        x = (b["stages"].get(key) or b["steps"].get(key) or {}).get("wall_ms", 0.0)
        y = (a["stages"].get(key) or a["steps"].get(key) or {}).get("wall_ms", 0.0)
        lines.append(f"| {key} | {s(x)} | {s(y)} | {d(x, y)} |")
    for title, rows in (("Critical chain, before", b["chain"]), ("Critical chain, after", a["chain"])):
        lines += ["", f"## {title}", ""]
        lines += [f"{'  ' * c['d']}- {s(c['e'] - c['s'])} {c['n']} ({c['s'] / 1000:.1f}–{c['e'] / 1000:.1f} s)" for c in rows if c["e"] - c["s"] >= 500]
    task = lambda r: {k: v["wall"] for k, v in r["tasks"].items()}
    lines += ["", "## Tasks that changed most (summed wall per task, ≥ 100 ms change)", "", "| Step | Task | Before | After | Change |", "|---|---|---:|---:|---:|"]
    for key, x, y in deltas(task(b), task(a))[:40] + deltas(task(b), task(a))[-10:]:
        step, label = key.split("|", 1)
        lines.append(f"| {step} | {label} | {s(x)} | {s(y)} | {d(x, y)} |")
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
    before, after = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    out = Path(sys.argv[sys.argv.index("--out") + 1]) if "--out" in sys.argv else after / "build-compare.html"
    title = sys.argv[sys.argv.index("--title") + 1] if "--title" in sys.argv else "Cold build: before and after"
    payload = {"title": title, "before": summarise(before), "after": summarise(after)}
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
