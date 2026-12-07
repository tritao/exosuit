"""ui_frames_report.py RESULT_DIR [RESULT_DIR ...] [--json OUT]: per stage of a ui_frames run (or any port scenario run),
frames, root builds (`B` lines of switch.txt) and their causes, the interval between frames (p50/p99/max ms) and frames
whose interval exceeds 16.7 ms and 33.3 ms, counted only while input is being sent (from the stage's first input to its
last input + 0.5 s), so idle gaps between inputs are not long frames."""
import collections
import json
import os
import sys


def pct(values, q):
    if not values:
        return None
    values = sorted(values)
    return values[min(len(values) - 1, int(round(q * (len(values) - 1))))]


def read(directory):
    freq, marks = None, []
    for line in open(os.path.join(directory, "marks.txt"), encoding="utf-8"):
        if line.startswith("#"):
            freq = int(line.split("frequency=")[1].split()[0])
            continue
        p = line.rstrip("\n").split(" ", 2)
        marks.append((p[0], int(p[1]), p[2] if len(p) > 2 else ""))
    frames, builds = [], []
    for line in open(os.path.join(directory, "switch.txt"), encoding="utf-8"):
        p = line.rstrip("\n").split(" ", 2)
        if len(p) >= 2 and p[1].isdigit():
            if p[0] == "R":
                frames.append(int(p[1]))
            elif p[0] == "B":
                builds.append((int(p[1]), p[2] if len(p) > 2 else ""))
    return freq, marks, frames, builds


def stages(directory):
    freq, marks, frames, builds = read(directory)
    out = collections.OrderedDict()
    starts = [(i, m) for i, m in enumerate(marks) if m[0] in ("stage", "end")]
    for (i, (kind, t0, name)), nxt in zip(starts, starts[1:] + [(len(marks), ("end", 1 << 62, ""))]):
        if kind != "stage":
            continue
        t1 = nxt[1][1]
        inputs = [m[1] for m in marks[i:nxt[0]] if m[0] == "input"]
        a = inputs[0] if inputs else t0
        b = (inputs[-1] if inputs else t1) + int(0.5 * freq)
        b = min(b, t1)
        fr = [f for f in frames if a <= f <= b]
        iv = [(y - x) * 1000.0 / freq for x, y in zip(fr, fr[1:])]
        bl = [c for t, c in builds if t0 <= t < t1]
        out[name] = {"frames": len([f for f in frames if t0 <= f < t1]), "root_builds": len(bl),
                     "causes": collections.Counter(bl).most_common(6),
                     "p50": pct(iv, 0.5), "p99": pct(iv, 0.99), "max": max(iv) if iv else None,
                     "over16": sum(1 for v in iv if v > 16.7), "over33": sum(1 for v in iv if v > 33.3), "inputs": len(inputs)}
    return out


def main(args):
    js = None
    if "--json" in args:
        js = args[args.index("--json") + 1]
        args = args[:args.index("--json")]
    allruns = {}
    for d in args:
        res = stages(d)
        allruns[d] = res
        print(d)
        for name, s in res.items():
            f = lambda v: "-" if v is None else "%.1f" % v
            print("  %-12s frames %4d builds %4d  p50 %6s p99 %6s max %6s  >16.7 %3d >33.3 %3d" % (
                name, s["frames"], s["root_builds"], f(s["p50"]), f(s["p99"]), f(s["max"]), s["over16"], s["over33"]))
            for cause, n in s["causes"]:
                print("      %4d %s" % (n, cause[:150]))
    if js:
        json.dump(allruns, open(js, "w"), indent=1)


if __name__ == "__main__":
    main(sys.argv[1:])
