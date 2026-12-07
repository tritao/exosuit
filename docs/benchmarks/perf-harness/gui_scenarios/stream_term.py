"""Fast terminal output, several times in one run: render_cost's stream-term stage on its own, for the stream freeze.

A new terminal prints 6000 numbered lines ROUNDS times (STREAM_ROUNDS, default 3), clearing the screen between rounds.
Per round the results hold the stream's seconds and its QPC span, so the frame intervals while it streamed can be read
from the run's switch.txt (stream_term_report.py). A round is frozen when its frame-interval p90 is above 150 ms (the
window stops drawing for most of a second and then jumps to the end).

Synthetic input only: runs under measure.ps1 -Drive stream_term or in isolated instances (instances.py)."""
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403
from gui_driver import qpc  # noqa: E402

LINES = 6000
ROUNDS = int(os.environ.get("STREAM_ROUNDS", "3"))
FIXTURE = port_fixture({"workspaces": ["alpha"], "open": "alpha"})


def run(gui):
    attached(gui, "Alpha")
    show_workbench(gui)
    before = terminal_ids(gui.state())
    gui.click(gui.element("New terminal", role="1"))
    fresh_terminal(gui, before, "New terminal adds a terminal to the catalog")
    gui.check("the shell prints its prompt", lambda s: "PS " in terminal_shown(s["state"]) or ">" in terminal_shown(s["state"]), 30,
              detail=lambda s: terminal_shown(s["state"])[-300:])
    snap = gui.snapshot()
    v = snap["viewport"]
    gui.call("exosuit.ui.activate", {"x": v["width"] * 0.6, "y": v["height"] * 0.5, "button": "left", "count": 1})
    time.sleep(1.0)
    for r in range(1, ROUNDS + 1):
        gui.call("exosuit.ui.type", {"text": '1..%d | %% { "s%d-line-$_ abcdefghijklmnopqrstuvwxyz 0123456789" }' % (LINES, r)})
        time.sleep(0.3)
        q0, started = qpc(), time.monotonic()
        key(gui, "enter")
        last = "s%d-line-%d " % (r, LINES)
        gui.check("round %d: the last streamed line shows" % r, lambda s: last in terminal_shown(s["state"]), 40,
                  detail=lambda s: terminal_shown(s["state"])[-200:])
        gui.results.append({"check": "stream %d" % r, "ok": True, "seconds": round(time.monotonic() - started, 2),
                            "q0": q0, "q1": qpc()})
        time.sleep(0.8)
        gui.call("exosuit.ui.type", {"text": "cls"})
        key(gui, "enter", 1.0)
    end(gui)
    close_window(gui)


if __name__ == "__main__":
    run_port(run)
