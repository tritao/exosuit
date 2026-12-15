"""A click on a group or workspace root row in the Workbench leaves that row selected. Entering a context brings in its
front tab, and the tree followed that tab: once a terminal of another group was open there, a click on a group or root
selected that terminal's row (2026-12-14). Terminal rows are clicked across groups first, as a user does. Synthetic
input only, so run through instances.py under the guard:

    pwsh -NoProfile -File docs/benchmarks/perf-harness/run-guarded.ps1 -TimeoutSeconds 240 -Exe python "-ArgLine:-I docs/benchmarks/perf-harness/instances.py parallel --count 1 --scenario workbench_group_click"
"""
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from m19_common import *  # noqa: F401,F403
from m19_sessions_drag import new_terminal

FIXTURE = {"workspaces": ["alpha"], "open": "alpha", "appArgs": ["--open-workbench"]}


def selected(s):
    return (s["state"].get("workbench") or {}).get("selected")


def run(gui):
    wid = attached(gui, "Alpha")
    show_workbench(gui)
    root_row = "w:" + wid
    root_ctx = gui.state()["context"]
    one = ensure_group(gui, wid, "One")
    two = ensure_group(gui, wid, "Two")
    one_row, two_row = row_key("g", wid, one), row_key("g", wid, two)
    t0 = new_terminal(gui, root_row)
    time.sleep(1.0)
    t1 = new_terminal(gui, one_row)
    time.sleep(1.0)
    t2 = new_terminal(gui, two_row)
    time.sleep(1.0)
    t3 = new_terminal(gui, two_row)
    time.sleep(1.0)
    gui.shot("click-00-setup")
    print("terminals: t0=%s (root) t1=%s (One) t2=%s t3=%s (Two)" % (t0[-8:], t1[-8:], t2[-8:], t3[-8:]), flush=True)
    t0_row, t1_row, t2_row, t3_row = row_key("t", wid, t0), row_key("t", wid, t1), row_key("t", wid, t2), row_key("t", wid, t3)
    groups = {one_row: ("One", one), two_row: ("Two", two)}
    names = {root_row: "root", one_row: "One", two_row: "Two", t0_row: "t0", t1_row: "t1", t2_row: "t2", t3_row: "t3"}
    # Open terminals by their rows (each makes its tab active), then switch groups and root by their rows, as a user does.
    steps = [t0_row, t3_row, t2_row, one_row, two_row, root_row, t1_row, two_row, one_row, root_row, t3_row, one_row, two_row, root_row]
    for attempt, target in enumerate(steps):
        gui.click(gui.element(target), fx=0.6)
        seen = []
        selected_samples = []
        for _ in range(8):  # 4 s: past the 1.5 s entered-row hold and the 2 s tree focus hold
            time.sleep(0.5)
            s = gui.snapshot()
            st = s["state"]
            sel = selected(s)
            selected_samples.append(sel)
            ctx = next((label for label, gid in groups.values() if st["context"].endswith("/" + gid)), "root")
            tab = next((p["tabs"][p["active"]]["title"] for p in st["panes"] if p["tabs"] and 0 <= p["active"] < len(p["tabs"])), None)
            seen.append("%s/ctx %s/tab %s" % (names.get(sel, sel), ctx, (tab or "-")[-8:]))
        print("click %d %s: selected/context/tab over 4 s %s" % (attempt + 1, names[target], sorted(set(seen), key=seen.index)), flush=True)
        gui.shot("click-%02d-%s" % (attempt + 1, names[target]))
        what = "workspace root" if target == root_row else ("group " + names[target] if target in groups else "terminal " + names[target])
        gui.check("click %d on %s keeps its row selected across 4 s" % (attempt + 1, what),
                  lambda s, t=target, samples=selected_samples: all(x == t for x in samples) and selected(s) == t, 2,
                  detail=lambda s, samples=selected_samples: ([names.get(x, x) for x in samples], s["state"]["context"][-12:]))
        if target in groups:
            label, gid = groups[target]
            gui.check("click %d enters group %s" % (attempt + 1, label),
                      lambda s, g=gid: s["state"]["context"].endswith("/" + g), 2,
                      detail=lambda s: s["state"]["context"][-12:])
        elif target == root_row:
            gui.check("click %d enters workspace root" % (attempt + 1),
                      lambda s: s["state"]["context"] == root_ctx, 2,
                      detail=lambda s: s["state"]["context"][-12:])


if __name__ == "__main__":
    main(run)
