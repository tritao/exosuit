"""A click on a group row in the Workbench leaves that group's row selected. Entering the group brings in its context's
front tab, and the tree followed that tab: once a terminal of another group was open there, a click on a group selected
that terminal's row (2026-12-14). Terminal rows are clicked across groups first, as a user does. Synthetic input only:

    python -I docs/benchmarks/perf-harness/instances.py parallel --count 1 --scenario workbench_group_click"""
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
    one = ensure_group(gui, wid, "One")
    two = ensure_group(gui, wid, "Two")
    one_row, two_row = row_key("g", wid, one), row_key("g", wid, two)
    t1 = new_terminal(gui, one_row)
    time.sleep(1.0)
    t2 = new_terminal(gui, two_row)
    time.sleep(1.0)
    t3 = new_terminal(gui, two_row)
    time.sleep(1.0)
    gui.shot("click-00-setup")
    print("terminals: t1=%s (One) t2=%s t3=%s (Two)" % (t1[-8:], t2[-8:], t3[-8:]))
    t1_row, t2_row, t3_row = row_key("t", wid, t1), row_key("t", wid, t2), row_key("t", wid, t3)
    names = {one_row: "One", two_row: "Two", t1_row: "t1", t2_row: "t2", t3_row: "t3"}
    # Open terminals by their rows (each makes its tab active), then switch groups by their rows, as a user does.
    steps = [t3_row, t2_row, one_row, two_row, t1_row, two_row, one_row, t3_row, one_row, two_row, one_row, two_row]
    for attempt, target in enumerate(steps):
        gui.click(gui.element(target), fx=0.6)
        seen = []
        for _ in range(8):  # 4 s: past the 1.5 s entered-row hold and the 2 s tree focus hold
            time.sleep(0.5)
            s = gui.snapshot()
            st = s["state"]
            ctx = "One" if st["context"].endswith(one) else "Two" if st["context"].endswith(two) else "root"
            tab = next((p["tabs"][p["active"]]["title"] for p in st["panes"] if p["tabs"] and 0 <= p["active"] < len(p["tabs"])), None)
            seen.append("%s/ctx %s/tab %s" % (names.get(selected(s), selected(s)), ctx, (tab or "-")[-8:]))
        print("click %d %s: selected/context/tab over 4 s %s" % (attempt + 1, names[target], sorted(set(seen), key=seen.index)))
        gui.shot("click-%02d-%s" % (attempt + 1, names[target]))
        what = "group " + names[target] if target in (one_row, two_row) else "terminal " + names[target]
        gui.check("click %d on %s keeps its row selected" % (attempt + 1, what),
                  lambda s, t=target: selected(s) == t, 2,
                  detail=lambda s: (names.get(selected(s), selected(s)), s["state"]["context"][-12:]))
        if target in (one_row, two_row):
            group = one if target == one_row else two
            gui.check("click %d enters group %s" % (attempt + 1, names[target]),
                      lambda s, g=group: s["state"]["context"].endswith("/" + g), 2,
                      detail=lambda s: s["state"]["context"][-12:])

if __name__ == "__main__":
    main(run)
