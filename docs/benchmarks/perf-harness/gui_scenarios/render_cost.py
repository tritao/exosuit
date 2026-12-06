"""What the window renders and what it costs: idle, editor typing and scrolling, terminal typing, streaming and scrolling.

Measures, per stage: frames (switch.txt), the editor process's CPU time and that of the run's other processes
(workspace service, exohost), and the renderer's counters (`exosuit.memory` renderer: frames, draw calls, uploaded
bytes, glyphs rasterized, render-plan compiles and reuses) read between stages, never inside one. DXGI presents come
from an ETW session around the whole run (render_cost.ps1 starts it; render_cost_report.py splits it by stage).

  idle-editor   8 s, long source file in front, caret in the editor: only the caret blink may draw
  type-editor   40 characters typed one at a time, 0.1 s apart: input -> frame
  page-editor   Page Down / Page Up for 4 s: frame interval while scrolling
  wheel-editor  wheel notches, 3 at a time, down then up
  type-term     `echo render-cost` one key at a time, Enter
  stream-term   a command prints 6000 numbered lines; the stage ends when the last one shows
  wheel-term    wheel notches over the terminal, up then down
  idle-term     6 s with the terminal in front: only the shell's cursor blink may draw

    measure.ps1 -Name <run> -Drive render_cost      then: python render_cost_report.py runs/<run>"""
import json
import os
import shutil
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403
from gui_driver import qpc  # noqa: E402

try:
    import psutil
except ImportError:  # CPU times are then not recorded
    psutil = None

SOURCE = "graphical/src/ui/ExosuitApp.hx"
LINES = 6000


def prepare(out, root, env, exohost):
    shutil.copyfile(os.path.join(root, SOURCE), os.path.join(out, "fixture", "alpha", "Big.hx"))


FIXTURE = port_fixture({"workspaces": ["alpha"], "open": "alpha"})


def _tree(gui):
    """The editor and the run's other hl.exe processes (exohost, the workspace service), by the run's state folder."""
    procs = {}
    if psutil is None:
        return procs
    run_dir = os.path.dirname(gui.out).replace("\\", "/").lower()
    for p in psutil.process_iter(["pid", "name", "cmdline", "environ"]):
        try:
            if p.info["name"] != "hl.exe":
                continue
            if p.info["pid"] == gui.pid:
                procs["editor"] = p
                continue
            cmd = " ".join(p.info["cmdline"] or []).replace("\\", "/").lower()
            if "haxeon/compiler" in cmd or "compiler-server" in cmd:
                continue
            env = p.info["environ"] or {}
            portable = (env.get("PRAGTICAL_PORTABLE") or env.get("EXOSUIT_EXOHOST_HOME") or "").replace("\\", "/").lower()
            if portable.startswith(run_dir):
                procs["other-%d" % p.info["pid"]] = p
        except (psutil.Error, OSError):
            continue
    return procs


def _sample(gui, label):
    """Counters at a stage boundary: CPU seconds and context switches per process, the renderer's cumulative counters."""
    row = {"label": label, "pid": gui.pid, "qpc": qpc(), "wall": time.time(), "procs": {}}
    for key, p in _tree(gui).items():
        try:
            t = p.cpu_times()
            # Per process: CPU seconds, context switches (how often its threads woke) and what it runs.
            row["procs"][str(p.pid)] = {"group": "editor" if key == "editor" else "others", "cpu": t.user + t.system,
                                        "switches": sum(p.num_ctx_switches()),
                                        "what": " ".join((p.info.get("cmdline") or [])[1:2])[-80:]}
        except psutil.Error:
            pass
    try:
        row["renderer"] = gui.call("exosuit.memory", {}).get("renderer")
    except Failure as failure:
        row["renderer"] = {"error": str(failure)}
    if not hasattr(gui, "samples"):
        gui.samples = []
    gui.samples.append(row)
    with open(os.path.join(gui.out, "samples.json"), "w") as f:
        json.dump(gui.samples, f, indent=1)


def stage(gui, name):
    """Counters, then the stage starts (the counters are read outside it)."""
    _sample(gui, "before " + name)
    begin(gui, name)


def gap(gui, name):
    """Ends the running stage: a stage `~name` that nothing measures, and the counters."""
    begin(gui, "~" + name)
    _sample(gui, "after " + name)


def run(gui):
    attached(gui, "Alpha")
    open_file(gui, "Big.hx")
    gui.wait("Big.hx in a tab", lambda s: "Big.hx" in tabs(s["state"]), 20)
    check_traced(gui)
    snap = gui.snapshot()
    v = snap["viewport"]
    ex, ey = v["width"] * 0.55, v["height"] * 0.45
    # The caret in the editor, at the start of a line in view.
    gui.call("exosuit.ui.activate", {"x": ex, "y": ey, "button": "left", "count": 1})
    time.sleep(1.5)

    stage(gui, "idle-editor")
    time.sleep(8)
    gap(gui, "idle-editor")

    stage(gui, "type-editor")
    type_keys(gui, "var renderCost = frames * 2 + glyphs;  ", 0.1)
    gap(gui, "type-editor")

    stage(gui, "page-editor")
    stop = time.monotonic() + 4
    down = True
    while time.monotonic() < stop:
        key(gui, "pagedown" if down else "pageup", 0.05)
        down = not down
    gap(gui, "page-editor")

    stage(gui, "wheel-editor")
    for notches in (-3,) * 8 + (3,) * 8:
        wheel(gui, ex, ey, notches)
        time.sleep(0.12)
    gap(gui, "wheel-editor")

    show_workbench(gui)
    before = terminal_ids(gui.state())
    gui.click(gui.element("New terminal", role="1"))
    fresh_terminal(gui, before, "New terminal adds a terminal to the catalog")
    gui.check("the shell prints its prompt", lambda s: "PS " in terminal_shown(s["state"]) or ">" in terminal_shown(s["state"]), 30,
              detail=lambda s: terminal_shown(s["state"])[-300:])
    snap = gui.snapshot()
    v = snap["viewport"]
    tx, ty = v["width"] * 0.6, v["height"] * 0.5
    gui.call("exosuit.ui.activate", {"x": tx, "y": ty, "button": "left", "count": 1})
    time.sleep(1.0)

    stage(gui, "type-term")
    type_keys(gui, "echo render-cost", 0.12)
    key(gui, "enter", 1.0)
    gap(gui, "type-term")

    gui.call("exosuit.ui.type", {"text": '1..%d | %% { "stream-line-$_ abcdefghijklmnopqrstuvwxyz 0123456789" }' % LINES})
    time.sleep(0.3)
    stage(gui, "stream-term")
    started = time.monotonic()
    key(gui, "enter")
    last = "stream-line-%d " % LINES
    gui.check("the last streamed line shows", lambda s: last in terminal_shown(s["state"]), 40,
              detail=lambda s: terminal_shown(s["state"])[-200:])
    gui.results.append({"check": "stream seconds", "ok": True, "seconds": round(time.monotonic() - started, 2)})
    gap(gui, "stream-term")

    stage(gui, "wheel-term")
    for notches in (3,) * 8 + (-3,) * 8:
        wheel(gui, tx, ty, notches)
        time.sleep(0.12)
    gap(gui, "wheel-term")

    stage(gui, "idle-term")
    time.sleep(6)
    gap(gui, "idle-term")
    end(gui)
    gui.shot("terminal")
    close_window(gui)


if __name__ == "__main__":
    run_port(run)
