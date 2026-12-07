"""Per round of gui_scenarios/stream_term.py: stream seconds, frames, frame-interval p50/p90/max, frozen or not.

    python -I stream_term_report.py RESULT_DIR [RESULT_DIR ...] [--json OUT]

RESULT_DIR holds results.json (a measure.ps1 run's result/ or an instances.py run's result/); switch.txt is read from it
or from its parent (instances.py writes it to the instance folder). A round is frozen when its p90 is above 150 ms."""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gui_driver import qpc_frequency  # noqa: E402


def pct(values, q):
    values = sorted(values)
    return values[min(len(values) - 1, int(round(q * (len(values) - 1))))] if values else None


def rounds(result_dir):
    results = json.load(open(os.path.join(result_dir, "results.json"), encoding="utf-8")).get("results", [])
    switch = next((p for p in (os.path.join(result_dir, "switch.txt"), os.path.join(os.path.dirname(result_dir), "switch.txt"))
                   if os.path.isfile(p)), None)
    ticks = []
    if switch:
        for line in open(switch, encoding="utf-8", errors="replace"):
            parts = line.split()
            if len(parts) >= 2 and parts[0] == "R" and parts[1].isdigit():
                ticks.append(int(parts[1]))
    f = qpc_frequency()
    out = []
    for r in results:
        if "q0" not in r:
            continue
        inside = [t for t in ticks if r["q0"] <= t <= r["q1"]]
        gaps = [(b - a) * 1000.0 / f for a, b in zip(inside, inside[1:])]
        p90 = pct(gaps, 0.9)
        out.append({"dir": result_dir, "round": r["check"], "seconds": r["seconds"], "frames": len(inside),
                    "p50": round(pct(gaps, 0.5), 1) if gaps else None, "p90": round(p90, 1) if gaps else None,
                    "max": round(max(gaps), 1) if gaps else None, "frozen": bool(p90 is None or p90 > 150)})
    return out


def main():
    args = sys.argv[1:]
    json_out = None
    if "--json" in args:
        i = args.index("--json")
        json_out = args[i + 1]
        del args[i:i + 2]
    rows = []
    for d in args:
        try:
            rows += rounds(d)
        except OSError as error:
            print("%s: %s" % (d, error))
    for r in rows:
        print("%-60s %-9s %6.2f s %4d frames p50 %6s p90 %6s max %7s %s" % (r["dir"][-60:], r["round"], r["seconds"], r["frames"],
              r["p50"], r["p90"], r["max"], "FROZEN" if r["frozen"] else "ok"))
    frozen = sum(r["frozen"] for r in rows)
    print("rounds %d, frozen %d" % (len(rows), frozen))
    if json_out:
        json.dump(rows, open(json_out, "w"), indent=1)


if __name__ == "__main__":
    main()
