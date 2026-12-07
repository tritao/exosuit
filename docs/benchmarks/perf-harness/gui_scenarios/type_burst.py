"""Editor typing only, for profiling the per-keystroke frame: the render_cost fixture (a 6000-line source file), caret in
the editor, 9 s for the language server, then 4 bursts of render_cost's
40 characters typed one at a time, 0.1 s apart, each burst ended by Enter.

    measure.ps1 -Name <run> -Drive type_burst [-DriveProfile sampling]   then: python render_cost_report.py runs/<run>"""
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403
import render_cost
from render_cost import stage, gap

prepare = render_cost.prepare
FIXTURE = render_cost.FIXTURE


def run(gui):
    attached(gui, "Alpha")
    open_file(gui, "Big.hx")
    gui.wait("Big.hx in a tab", lambda s: "Big.hx" in tabs(s["state"]), 20)
    check_traced(gui)
    v = gui.snapshot()["viewport"]
    gui.call("exosuit.ui.activate", {"x": v["width"] * 0.55, "y": v["height"] * 0.45, "button": "left", "count": 1})
    time.sleep(float(os.environ.get("TYPE_BURST_WAIT", "9")))  # as render_cost's idle-editor stage: the language server's diagnostics are in by then
    stage(gui, "type-editor")
    for _ in range(4):
        type_keys(gui, "var renderCost = frames * 2 + glyphs;  ", 0.1)
        key(gui, "enter", 0.05)
    gap(gui, "type-editor")
    end(gui)
    time.sleep(0.5)
    gui.shot("typed")
    close_window(gui)


if __name__ == "__main__":
    run_port(run)
