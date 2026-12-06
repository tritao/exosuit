"""render_cost_report.py RUN_DIR [RUN_DIR ...] [--json OUT]: per stage of a gui_scenarios/render_cost.py run, what the
window rendered and what it cost.

Reads RUN_DIR/result (switch.txt, marks.txt, samples.json, results.json; see port_frames.py) and RUN_DIR/dxgi.csv when
render_cost.ps1 recorded DXGI's ETW events (clock: QueryPerformanceCounter, like the marks). Per stage:

  fps          frames the app rendered per second (switch.txt)
  presents/s   IDXGISwapChain::Present calls of the editor process per second (ETW), when recorded
  input ms     input -> first frame p50/p90 (marks.txt inputs), as port_frames.py measures it
  interval ms  frame interval p50/p90
  cpu %        editor process CPU (user+kernel) over the stage, of one core; `others` the run's other hl.exe
  per frame    renderer counter deltas divided by the frames: draw calls, uploaded KB, glyphs rasterized, plan compiles

Several RUN_DIRs: each stage's median over the runs (repeat noisy measurements), and every run's value."""
import csv
import json
import os
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import port_frames  # noqa: E402

COUNTERS = [("gpuFrames", "gpu frames"), ("drawCalls", "draws"), ("uploadBytes", "upload B"), ("glyphsRasterized", "glyphs"),
            ("glyphUploads", "glyph uploads"), ("atlasRebuilds", "atlas rebuilds"), ("planCompiles", "plan compiles"),
            ("planReuses", "plan reuses"), ("displayListBytes", "display list B"), ("textLayoutMisses", "text layout misses")]


def dxgi_presents(run_dir, pid):
    """Wall-clock times (Unix seconds) of the editor's Present calls, from dxgi.csv (tracerpt of the DXGI provider)."""
    path = os.path.join(run_dir, "dxgi.csv")
    if not os.path.isfile(path):
        return None
    ticks = []
    with open(path, encoding="utf-8", errors="replace") as f:
        reader = csv.reader(f)
        header = None
        for row in reader:
            row = [c.strip() for c in row]
            if header is None:
                if row and row[0] == "Event Name":
                    header = row
                continue
            if len(row) < len(header):
                continue
            item = dict(zip(header, row))
            # Microsoft-Windows-DXGI event 42: IDXGISwapChain::Present start. tracerpt writes FILETIME stamps.
            if item.get("Event ID") != "42" or item.get("Type") != "Start":
                continue
            # A DXGI_PRESENT_TEST present only asks whether the window is occluded (NativeKit does it before each
            # frame): it shows nothing. Its flags follow the User Data column, which the header does not name.
            if any("DXGI_PRESENT_TEST" in cell for cell in row[len(header) - 1:]):
                continue
            try:
                if pid is not None and int(item.get("PID", "0"), 0) != pid:
                    continue
                ticks.append((int(item.get("Clock-Time", "0")) - 116444736000000000) / 1e7)
            except ValueError:
                continue
    return ticks


def analyze(run_dir):
    result_dir = os.path.join(run_dir, "result")
    frames = port_frames.analyze(result_dir)
    samples = json.load(open(os.path.join(result_dir, "samples.json"))) if os.path.isfile(os.path.join(result_dir, "samples.json")) else []
    results = json.load(open(os.path.join(result_dir, "results.json"))) if os.path.isfile(os.path.join(result_dir, "results.json")) else {}
    pid = samples[0].get("pid") if samples else None
    presents = dxgi_presents(run_dir, pid)
    frequency = port_frames.qpc_frequency()
    stages, _ = port_frames.stages_of(result_dir)
    spans = {name: (start, stop) for name, start, stop, _ in stages}
    by_label = {s["label"]: s for s in samples}
    delivered, rendered = [], []
    switch = os.path.join(result_dir, "switch.txt")
    if os.path.isfile(switch):
        for line in open(switch, encoding="utf-8", errors="replace"):
            parts = line.split()
            if len(parts) >= 2 and parts[1].isdigit():
                if parts[0] == "D":
                    delivered.append(int(parts[1]))
                elif parts[0] == "R":
                    rendered.append(int(parts[1]))
    presents = sorted(presents) if presents is not None else None
    stage_stop = lambda n: spans[n][1] if n in spans else None
    out = {}
    for stage in frames["stages"]:
        name = stage["stage"]
        if name.startswith("~"):
            continue
        row = {"seconds": stage["seconds"], "frames": stage["frames"], "fps": stage["fps"],
               "input_p50": (stage["input_ms"] or {}).get("p50"), "input_p90": (stage["input_ms"] or {}).get("p90"),
               "interval_p50": (stage["interval_ms"] or {}).get("p50"), "interval_p90": (stage["interval_ms"] or {}).get("p90"),
               "inputs_without_frame": stage["inputs_without_frame"]}
        # Where the input -> frame time goes: driver send -> the app dispatches it (switch.txt D) -> next rendered frame (R). Each input counts once, with the first D after it (D marks exist from 12-06).
        inputs = next((i for n, _, _, i in stages if n == name), [])
        if inputs and delivered:
            to_app, to_frame = [], []
            for tick in inputs:
                d = next((t for t in delivered if t >= tick), None)
                if d is None or (stage_stop(name) is not None and d >= stage_stop(name)):
                    continue
                to_app.append((d - tick) * 1000.0 / frequency)
                r = next((t for t in rendered if t >= d), None)
                if r is not None:
                    to_frame.append((r - d) * 1000.0 / frequency)
            # Frame -> present is left out: the DXGI stamps (FILETIME) map onto QPC only through the samples' clock pair,
            # which is not exact enough for a few milliseconds.
            for key, values in (("input_to_app", to_app), ("app_to_frame", to_frame)):
                if values:
                    row[key + "_p50"] = round(statistics.median(values), 2)
        if presents is not None and name in spans and stage["seconds"] > 0 and samples:
            # Stage marks are QPC ticks; the samples carry both clocks.
            start, stop = (samples[0]["wall"] + (t - samples[0]["qpc"]) / frequency for t in spans[name])
            row["presents_per_s"] = round(sum(1 for t in presents if start <= t < stop) / stage["seconds"], 2)
        before, after = by_label.get("before " + name), by_label.get("after " + name)
        if before and after:
            wall = after["wall"] - before["wall"]
            # Processes present at both ends of the stage only (a language server may start or end inside one).
            pb, pa = before.get("procs", {}), after.get("procs", {})
            for group in ("editor", "others"):
                both = [pid for pid in pa if pid in pb and pa[pid]["group"] == group]
                if both:
                    row["cpu_%s_pct" % group] = round(100.0 * sum(pa[p]["cpu"] - pb[p]["cpu"] for p in both) / wall, 1)
                    row["wakeups_%s_per_s" % group] = round(sum(pa[p]["switches"] - pb[p]["switches"] for p in both) / wall, 1)
            rb, ra = before.get("renderer") or {}, after.get("renderer") or {}
            gpu_frames = (ra.get("gpuFrames") or 0) - (rb.get("gpuFrames") or 0)
            row["gpu_frames"] = gpu_frames
            for key, _ in COUNTERS[1:]:
                if key in ra and key in rb:
                    delta = ra[key] - rb[key]
                    row[key + "_per_frame"] = round(delta / gpu_frames, 1) if gpu_frames > 0 else (0 if delta == 0 else delta)
        out[name] = row
    extra = {r.get("check"): r for r in (results.get("results", []) if isinstance(results, dict) else [])}
    if "stream seconds" in extra:
        out.setdefault("stream-term", {})["stream_seconds"] = extra["stream seconds"].get("seconds")
    failed = [r.get("check") for r in (results.get("results", []) if isinstance(results, dict) else []) if not r.get("ok", True)]
    return {"run": run_dir, "stages": out, "failed_checks": failed}


def main():
    args = sys.argv[1:]
    json_out = None
    if "--json" in args:
        i = args.index("--json")
        json_out = args[i + 1]
        del args[i:i + 2]
    runs = [analyze(a) for a in args]
    names = []
    for r in runs:
        for n in r["stages"]:
            if n not in names:
                names.append(n)
    summary = {}
    for name in names:
        rows = [r["stages"].get(name) for r in runs if r["stages"].get(name)]
        keys = []
        for row in rows:
            for k in row:
                if k not in keys:
                    keys.append(k)
        summary[name] = {}
        print("[%s]" % name)
        for k in keys:
            values = [row[k] for row in rows if isinstance(row.get(k), (int, float))]
            if not values:
                continue
            med = statistics.median(values)
            summary[name][k] = med
            print("  %-26s %10s   %s" % (k, round(med, 2), " ".join(str(v) for v in values) if len(values) > 1 else ""))
    for r in runs:
        if r["failed_checks"]:
            print("FAILED checks in %s: %s" % (r["run"], r["failed_checks"]))
    if json_out:
        with open(json_out, "w") as f:
            json.dump({"runs": runs, "median": summary}, f, indent=1)


if __name__ == "__main__":
    main()
