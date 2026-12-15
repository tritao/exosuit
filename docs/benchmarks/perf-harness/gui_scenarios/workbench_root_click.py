"""A click on the open workspace's own row in the Workbench tree (its root): the window stays up. WorkbenchPanel's
selection callback cancels a pending row focus with TreeView.focusItem(null), which threw a Null access while the strict
tree took a non-null key (2026-12-14). Then a click on a group row and on the root again. Synthetic input only, so it runs
through instances.py:

    python -I docs/benchmarks/perf-harness/instances.py parallel --count 1 --scenario workbench_root_click"""
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from m19_common import *  # noqa: F401,F403

FIXTURE = {"workspaces": ["alpha"], "open": "alpha", "appArgs": ["--open-workbench"]}


def run(gui):
    wid = attached(gui, "Alpha")
    for attempt in range(3):
        gui.click(workspace_row(gui, wid))
        time.sleep(0.8)
        gui.check("window alive after root click %d" % (attempt + 1), lambda s: s is not None, 6)
    ensure_group(gui, wid)
    gui.click(row(gui, "g:" + wid + "|"))
    time.sleep(0.8)
    gui.click(workspace_row(gui, wid))
    time.sleep(0.8)
    gui.check("window alive after group then root click", lambda s: s is not None, 6)


if __name__ == "__main__":
    main(run)
