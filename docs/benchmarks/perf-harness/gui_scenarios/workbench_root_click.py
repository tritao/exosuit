"""A click on the open workspace's own row in the Workbench tree (its root): the window stays up and keeps the root
selected. WorkbenchPanel's selection callback cancels a pending row focus with TreeView.focusItem(null), which threw a
Null access while the strict tree took a non-null key (2026-12-14). Then a click on a group row and on the root again.
Synthetic input only, so it runs through instances.py under the guard:

    pwsh -NoProfile -File docs/benchmarks/perf-harness/run-guarded.ps1 -TimeoutSeconds 240 -Exe python "-ArgLine:-I docs/benchmarks/perf-harness/instances.py parallel --count 1 --scenario workbench_root_click"
"""
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from m19_common import *  # noqa: F401,F403

FIXTURE = {"workspaces": ["alpha"], "open": "alpha", "appArgs": ["--open-workbench"]}


def selected(s):
    return (s["state"].get("workbench") or {}).get("selected")


def run(gui):
    wid = attached(gui, "Alpha")
    root_row = "w:" + wid
    root_ctx = gui.state()["context"]
    for attempt in range(3):
        gui.click(workspace_row(gui, wid))
        time.sleep(0.8)
        gui.check("window alive after root click %d" % (attempt + 1), lambda s: s is not None, 6)
        gui.check("root click %d keeps workspace root selected" % (attempt + 1),
                  lambda s: selected(s) == root_row, 2, detail=selected)
        gui.check("root click %d stays on workspace root context" % (attempt + 1),
                  lambda s: s["state"]["context"] == root_ctx, 2, detail=lambda s: s["state"]["context"])
    gid = ensure_group(gui, wid)
    group_row = row_key("g", wid, gid)
    gui.click(gui.element(group_row))
    time.sleep(0.8)
    gui.check("group click keeps group row selected", lambda s: selected(s) == group_row, 2, detail=selected)
    gui.check("group click enters group context", lambda s: s["state"]["context"].endswith("/" + gid), 2,
              detail=lambda s: s["state"]["context"])
    gui.click(workspace_row(gui, wid))
    time.sleep(0.8)
    gui.check("window alive after group then root click", lambda s: s is not None, 6)
    gui.check("root click after group keeps workspace root selected", lambda s: selected(s) == root_row, 2, detail=selected)
    gui.check("root click after group returns to workspace root context",
              lambda s: s["state"]["context"] == root_ctx, 2, detail=lambda s: s["state"]["context"])


if __name__ == "__main__":
    main(run)
