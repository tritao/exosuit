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
            ("glyphUploads", "glyph uploads"), ("atlasRebuilds", "atlas rebuilds"), ("displayListCount", "display lists"),
            ("renderPlanCommands", "plan cmds"), ("displayListBytes", "display list B"), ("textLayoutMisses", "text layout misses")]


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
    delivered, rendered, phases, revisions = [], [], {}, {}
    switch = os.path.join(result_dir, "switch.txt")
    if os.path.isfile(switch):
        for line in open(switch, encoding="utf-8", errors="replace"):
            parts = line.split()
            if len(parts) >= 2 and parts[1].isdigit():
                if parts[0] == "D":
                    delivered.append(int(parts[1]))
                elif parts[0] == "R":
                    rendered.append(int(parts[1]))
                elif parts[0] == "F" and len(parts) >= 4 and rendered and parts[2].isdigit() and parts[3].isdigit():
                    # After each R (from 12-06b): the ticks its build and layout started and ended.
                    phases[rendered[-1]] = (int(parts[2]), int(parts[3]))
                    if len(parts) >= 5 and parts[4].lstrip("-").isdigit():
                        revisions[rendered[-1]] = int(parts[4])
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
        # Input -> the first frame that shows the edit (the active document's revision moved past the one shown when
        # the input was sent): typing only, where a key's first frame may come before its character is inserted.
        to_edit = []
        if revisions:
            shown = sorted(revisions.items())
            for tick in inputs:
                before = [rev for t, rev in shown if t < tick]
                if not before:
                    continue
                edit = next((t for t, rev in shown if t >= tick and rev > before[-1]), None)
                if edit is not None and (stage_stop(name) is None or edit < stage_stop(name) + frequency):
                    to_edit.append((edit - tick) * 1000.0 / frequency)
        if to_edit and len(to_edit) >= len(inputs) // 2:
            row["input_to_edit_p50"] = round(statistics.median(to_edit), 2)
            row["input_to_edit_p90"] = round(sorted(to_edit)[int(0.9 * (len(to_edit) - 1))], 2)
        if inputs and delivered:
            to_app, to_frame, to_build, build, render = [], [], [], [], []
            for tick in inputs:
                d = next((t for t in delivered if t >= tick), None)
                if d is None or (stage_stop(name) is not None and d >= stage_stop(name)):
                    continue
                to_app.append((d - tick) * 1000.0 / frequency)
                r = next((t for t in rendered if t >= d), None)
                if r is not None:
                    to_frame.append((r - d) * 1000.0 / frequency)
                    # app_to_frame split by the F mark: waiting for the frame (and its prepare), build+layout, render.
                    if r in phases and d <= phases[r][0] <= phases[r][1] <= r:
                        start, stop = phases[r]
                        to_build.append((start - d) * 1000.0 / frequency)
                        build.append((stop - start) * 1000.0 / frequency)
                        render.append((r - stop) * 1000.0 / frequency)
            # Frame -> present is left out: the DXGI stamps (FILETIME) map onto QPC only through the samples' clock pair,
            # which is not exact enough for a few milliseconds.
            for key, values in (("input_to_app", to_app), ("app_to_frame", to_frame), ("app_to_build", to_build),
                                ("frame_build", build), ("frame_render", render)):
                if values:
                    row[key + "_p50"] = round(statistics.median(values), 2)
            if build:
                row["phase_split_n"] = len(build)  # inputs whose frame carried an F mark: what the phase medians are of
        if presents is not None and name in spans and stage["seconds"] > 0 and samples:
            # Stage marks are QPC ticks; the samples carry both clocks.
            start, stop = (samples[0]["wall"] + (t - samples[0]["qpc"]) / frequency for t in spans[name])
            row["presents_per_s"] = round(sum(1 for t in presents if start <= t < stop) / stage["seconds"], 2)
        before, after = by_label.get("before " + name), by_label.get("after " + name)
        if before and after:
            wall = after["wall"] - before["wall"]
            # Include processes that started during the stage (baseline 0) as well as those present at both ends.
            pb, pa = before.get("procs", {}), after.get("procs", {})
            if wall > 0:
                for group in ("editor", "others"):
                    pids = [p for p in pa if pa[p]["group"] == group]
                    if pids:
                        cpu_delta = sum(max(0.0, pa[p]["cpu"] - (pb[p]["cpu"] if p in pb else 0.0)) for p in pids)
                        sw_delta = sum(max(0, pa[p]["switches"] - (pb[p]["switches"] if p in pb else 0)) for p in pids)
                        row["cpu_%s_pct" % group] = round(100.0 * cpu_delta / wall, 1)
                        row["wakeups_%s_per_s" % group] = round(sw_delta / wall, 1)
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
