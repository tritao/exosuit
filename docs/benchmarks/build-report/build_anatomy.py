#!/usr/bin/env python3
"""Writes build-anatomy.html for a cold-e2e run: one self-contained page (data embedded) with the whole build on one
zoomable timeline (CPU by kind of work, every logical CPU, every process and ninja step), the critical chain, and the
drill-downs (haxeon compiler phases, stock Haxe --times, CMake configure profiles, MSVC compile timing).

Usage: build_anatomy.py <run folder> [--drill <drill folder>] [--out <html>] [--budget <seconds>]

The drill folder defaults to the one meta.json names ("drill", relative to the run folder); without either the page has
no drill-downs. --budget sets the wall-clock budget the page compares the build with (none by default).
"""

from __future__ import annotations

import json
import re
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent

# Kinds of process folded into the eight groups the page colours (categorical slots, fixed order).
GROUPS = [
    ("compile", "C/C++ compile"),
    ("haxeon", "haxeon compiler"),
    ("link", "Link and archive"),
    ("configure", "CMake configure and checks"),
    ("orchestration", "Build orchestration"),
    ("stockhaxe", "Stock Haxe"),
    ("background", "Defender and indexers"),
    ("other", "Other programs"),
]


def group_of(kind: str, name: str) -> str:
    k, n = kind.lower(), name.lower()
    if kind == "C/C++ compile" or kind == "ccache" or n in ("ml64.exe", "rc.exe", "cvtres.exe", "mt.exe", "cmcldeps.exe"):
        return "compile"
    if kind in ("haxeon compiler (self-hosted)", "haxeon compiler worker (resident)"):
        return "haxeon"
    if kind == "link / archive":
        return "link"
    if kind == "cmake configure":
        return "configure"
    if kind == "stock Haxe compile":
        return "stockhaxe"
    if kind in ("Defender", "indexers"):
        return "background"
    if kind == "other programs":
        return "other"
    return "orchestration"


def short_tree(tree: str) -> str:
    parts = tree.split("/")
    if "host" in parts:
        name = parts[parts.index("host") + 1]
        return re.sub(r"-[0-9a-f]{10}$", "", name)
    if "windows-msvc" in parts:
        return "haxeon native preset"
    return parts[-1]


def drill_folder(run: Path, given: str | None, notes: list[str]) -> Path | None:
    """The drill-down folder of a run: the one given, else the one its meta.json names (relative to the run folder),
    else none. Drill-downs replay one run's tasks, so another run's are never picked up by default."""
    meta_path = run / "meta.json"
    meta = json.loads(meta_path.read_text(encoding="utf-8-sig")) if meta_path.exists() else {}
    folder = Path(given) if given else (run / meta["drill"] if meta.get("drill") else None)
    if folder is None:
        notes.append("No drill-down data: none given (--drill) and meta.json names none.")
        return None
    if not (folder / "drill.json").exists():
        notes.append(f"No drill-down data: {folder} holds no drill.json.")
        return None
    return folder.resolve()


def relative_to_root(path: str, root: str) -> str | None:
    """A path from a command line relative to the run's checkout root (both in any slash style or case), or None."""
    norm = path.replace("\\", "/").strip('"')
    base = root.replace("\\", "/").rstrip("/") + "/"
    return norm[len(base):] if root and norm.lower().startswith(base.lower()) else None


def build_data(run: Path, drill: Path | None, notes: list[str] | None = None, budget_s: float | None = None) -> dict:
    """Everything the anatomy page shows for one run (and the comparison page shows for two)."""
    notes = list(notes or [])
    rep = json.loads((run / "report.json").read_text(encoding="utf-8"))
    drilled = json.loads((drill / "drill.json").read_text(encoding="utf-8")) if drill and (drill / "drill.json").exists() else {}
    root_dir = str(rep["meta"].get("root") or "")
    exit_waits = {s["process"]: s for s in rep["stages"].values() if s.get("exit_wait")}

    procs = rep["processes"]
    index = {p["key"]: i for i, p in enumerate(procs)}
    children = defaultdict(list)
    for i, p in enumerate(procs):
        if p["parent"] in index:
            children[index[p["parent"]]].append(i)
    root = min(range(len(procs)), key=lambda i: procs[i]["start_ms"])

    # Depth in the process tree, for drawing children below their parents.
    depth = [0] * len(procs)
    order = [root]
    while order:
        i = order.pop()
        for c in children[i]:
            depth[c] = depth[i] + 1
            order.append(c)

    def on_path(i):
        p = procs[i]
        return not p["detached"] and p["name"].lower() != "conhost.exe" and p["wall_ms"] > 0

    # The critical chain inside a process: walking back from its end, the child that finished last before that point;
    # a stretch with no such child is the process's own time (its own work, or waiting for something not a process).
    def chain(i, level):
        p = procs[i]
        kids = sorted((c for c in children[i] if on_path(c)), key=lambda c: procs[c]["end_ms"])
        steps, t = [], p["end_ms"]
        while True:
            candidates = [c for c in kids if procs[c]["end_ms"] <= t + 5 and procs[c]["end_ms"] > p["start_ms"]]
            if not candidates:
                break
            c = max(candidates, key=lambda c: procs[c]["end_ms"])
            if t - procs[c]["end_ms"] > 50:
                gap = {"gap": True, "start": procs[c]["end_ms"], "end": t}
                if t == p["end_ms"] and p["key"] in exit_waits:
                    gap["wait"] = "exit wait"
                steps.append(gap)
            node = {"i": c, "start": procs[c]["start_ms"], "end": procs[c]["end_ms"]}
            if level < 7 and procs[c]["wall_ms"] >= 400 and children[c]:
                node["steps"] = chain(c, level + 1)
            steps.append(node)
            t = procs[c]["start_ms"]
            kids = [k for k in kids if k != c and procs[k]["end_ms"] <= t + 5]
        if t - p["start_ms"] > 50:
            steps.append({"gap": True, "start": p["start_ms"], "end": t})
        steps.reverse()
        return steps

    critical = chain(root, 0)
    on_critical = set()

    def mark(steps):
        for s in steps:
            if not s.get("gap"):
                on_critical.add(s["i"])
                mark(s.get("steps", []))
    mark(critical)

    # The page's process table: short keys, trimmed commands.
    group_ids = [g for g, _ in GROUPS]
    rows = []
    for i, p in enumerate(procs):
        m = p.get("main_thread") or {}
        rows.append({
            "pid": p["pid"], "n": p["name"], "g": group_ids.index(group_of(p["kind"], p["name"])), "k": p["kind"],
            "st": p["stage"], "sp": p["step"], "s": round(p["start_ms"], 1), "e": round(p["end_ms"], 1),
            "c": p["cpu_ms"], "pc": p.get("p_core_ms", 0), "ec": p.get("e_core_ms", 0), "th": p["threads"],
            "d": depth[i], "par": index.get(p["parent"], -1), "x": p["detached"], "cr": i in on_critical,
            "cmd": p["cmd"][:700], "ex": p["exit"],
            "m": {"c": m.get("cpu_ms", 0), "r": m.get("ready_ms", 0), "w": m.get("waits_ms", {}),
                  "pc": m.get("p_core_ms", 0), "ec": m.get("e_core_ms", 0)} if m else None,
            "rb": p["readied_by"], "io": p["disk"], "f": sum(p["file_io"].values()), "hf": p["hard_faults"],
        })

    edges = [{"t": short_tree(e["tree"]), "o": e["output"], "s": round(e["abs_start_ms"], 1), "e": round(e["abs_end_ms"], 1)}
             for e in rep["ninja_edges"] if e["abs_start_ms"] is not None]

    # Sources compiled in more than one tree.
    by_source = defaultdict(list)
    for e in edges:
        m = re.search(r"([^/\\]+\.(?:c|cc|cpp|cxx))\.obj$", e["o"])
        if m:
            by_source[m.group(1)].append({"tree": e["t"], "ms": round(e["e"] - e["s"], 1)})
    duplicates = sorted(([k, v] for k, v in by_source.items() if len(v) > 1), key=lambda kv: -sum(x["ms"] for x in kv[1]))

    # CPU by group over time: the analysis keeps it by kind; fold kinds into groups.
    names_by_kind = {}
    for p in procs:
        names_by_kind.setdefault(p["kind"], p["name"])
    cpu_by_group = {g: [0.0] * len(rep["timeline"]) for g in group_ids}
    for kind, series in rep["cpu_by_kind"].items():
        g = group_of(kind, names_by_kind.get(kind, kind))
        target = cpu_by_group[g]
        for j, v in enumerate(series[:len(target)]):
            target[j] += v
    cpu_by_group = {g: [round(v, 2) for v in vs] for g, vs in cpu_by_group.items()}

    # Tie each drill-down to the same task inside the measured build, so the page can set "in the build" beside
    # "replayed alone" for every one of them.
    in_build: dict = {"haxeon": {}, "cmake": {}, "msvc": {}, "stock": None}
    for i, p in enumerate(procs):
        cmd = p["cmd"].replace("\\", "/")
        # The app is the output's folder relative to the checkout root (meta.json's root), wherever the checkout is.
        m = re.search(r"--output=\"?([^\"\s]+/host/main\.hl)", cmd)
        rel = relative_to_root(m.group(1), root_dir) if m else None
        app = re.match(r"(.+?)/build/(?:(terminal-host)/)?host/main\.hl$", rel) if rel else None
        if p["name"] == "hl.exe" and "bootstrap/compiler.hl" in cmd and app:
            in_build["haxeon"][app.group(2) or app.group(1)] = i
        if p["kind"] == "stock Haxe compile" and (in_build["stock"] is None or p["wall_ms"] > procs[in_build["stock"]]["wall_ms"]):
            in_build["stock"] = i
        m = re.search(r" -B \S*/native-cache/host/([^/]+)/", cmd)
        if p["kind"] == "cmake configure" and m and " -S " in cmd:
            in_build["cmake"][m.group(1)] = i
        if p["kind"] == "cmake configure" and "--preset windows-msvc" in cmd:
            in_build["cmake"]["windows-msvc"] = i
    for entry in drilled.get("msvc", []):
        tree, obj = entry.get("tree", ""), entry.get("object", "")
        hits = [e for e in rep["ninja_edges"] if e["abs_start_ms"] is not None and f"/{tree}/" in f"/{e['tree']}/" and e["output"] == obj]
        if hits:
            in_build["msvc"][entry["source"]] = round(hits[0]["abs_end_ms"] - hits[0]["abs_start_ms"], 1)

    meta = rep["meta"]
    if "logical_cpus" not in rep:
        notes.append("report.json predates the recorded CPU sets: re-run e2e_analyze.py; CPUs are taken from the trace.")
    cpu_ids = rep.get("logical_cpus") or sorted(int(c) for c in rep["per_core"])
    data = {
        "inBuild": in_build,
        "meta": {
            "name": meta.get("name"), "exosuit": str(meta.get("exosuitCommit", ""))[:10], "haxeon": str(meta.get("haxeonCommit", ""))[:10],
            "machine": meta.get("machine", {}), "defender": meta.get("defender"), "started": meta.get("started"),
            "selfHosted": meta.get("selfHosted"), "exit": meta.get("exitCode"), "root": root_dir,
            "mode": meta.get("mode"), "ref": meta.get("ref"),
        },
        "notes": rep.get("notes", []) + notes, "summary": rep.get("summary"), "budgetMs": budget_s * 1000 if budget_s else None,
        "cpuIds": cpu_ids, "perfSource": rep.get("performance_cpus_source"),
        "timelineStart": rep["timeline"][0]["t_ms"] if rep["timeline"] else 0,
        "wall": rep["wall_ms"], "util": rep["utilization"], "bucket": rep["bucket_ms"], "perf": rep.get("performance_cpus"),
        "groups": [{"id": g, "label": label} for g, label in GROUPS],
        "procs": rows, "edges": edges, "critical": critical,
        "cpuByGroup": cpu_by_group, "perCore": rep["per_core"],
        "outside": rep["outside_build_cpu_ms"], "stages": rep["stages"], "steps": rep.get("steps", {}),
        "log": [[round(t, 1), x[:200]] for t, x in rep["log"] if t is not None],
        "duplicates": duplicates, "drill": drilled,
    }
    return data


def label_of(p: dict) -> str:
    """A name for a process that is stable across runs (pids and times are not): program plus what it works on."""
    c = p["cmd"].replace("\\", "/")
    # The CLI and the resident worker are both hl.exe with nothing below to tell them apart.
    if p.get("k") == "haxeon compiler worker (resident)":
        return f"{p['n']} · resident compiler worker"
    if p.get("k") == "haxeon CLI":
        return (f"{p['n']} · haxeon CLI " + ("build" if " build " in f" {c} " else "")).strip()
    for pattern, fmt in (
        (r"--output=[^\"]*?/(?:(agent)/build/(terminal-host)|([^/]+)/build)/host/main\.hl", "haxeon compile {}"),
        (r" -S \S*?/([^/\s]+(?:/native)?)\s", "configure {}"),
        (r"[\/]([^\/\s\"]+\.(?:c|cc|cpp|cxx))", "{}"),
        (r"--build\s+\"?\S*?/host/([^/\s\"]+)", "build {}"),
    ):
        m = re.search(pattern, c)
        if m:
            groups = [g for g in m.groups() if g]
            arg = groups[-1] if groups else ""
            return f"{p['n']} · {fmt.format(re.sub(r'-[0-9a-f]{10}$', '', arg))}".strip()
    return p["n"]


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    run = Path(sys.argv[1]).resolve()
    arg = lambda name: sys.argv[sys.argv.index(name) + 1] if name in sys.argv else None
    notes: list[str] = []
    drill = drill_folder(run, arg("--drill"), notes)
    out = Path(arg("--out")) if arg("--out") else run / "build-anatomy.html"
    budget = float(arg("--budget")) if arg("--budget") else None
    data = build_data(run, drill, notes, budget)
    for note in data["notes"]:
        print(f"note: {note}")
    rows = data["procs"]
    template = (HERE / "build_anatomy.template.html").read_text(encoding="utf-8")
    payload = json.dumps(data, separators=(",", ":")).replace("</", "<\\/")
    out.write_text(template.replace("/*__DATA__*/null", payload), encoding="utf-8")
    print(f"wrote {out} ({out.stat().st_size // 1024} KB, {len(rows)} processes, {len(data['edges'])} ninja steps)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
