"""Frame intervals and root builds of the common workbench interactions (goal-1206b track U).

  hover-tree    the pointer moves over 40 Files rows one after the other, 60 ms apart
  hover-tabs    the pointer moves over the open tabs, back and forth, 60 ms apart
  open-files    6 files opened from the Files tree by double click
  switch-tabs   Ctrl+Tab 12 times, 150 ms apart
  wheel-tree    wheel notches over the Files tree, down then up
  palette       Ctrl+Shift+P, "toggle" one key at a time, Down x3, Escape; three times
  sidebar       Toggle Left Sidebar (Ctrl+B) four times
  idle          4 s, nothing sent

Every stage is measured from switch.txt (`R` frames, `B` root builds with EXOSUIT_SWITCH_TRACE) and marks.txt:
    measure.ps1 -Name <run> -Drive ui_frames      then: python ui_frames_report.py runs/<run>/result"""
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403

FILES = 60


def prepare(out, root, env, exohost):
    folder = os.path.join(out, "fixture", "alpha")
    for index in range(FILES):
        with open(os.path.join(folder, "f%02d.txt" % index), "w") as f:
            f.write(("file %d line\n" % index) * 200)


FIXTURE = port_fixture({"workspaces": ["alpha"], "open": "alpha",
                        "env": {"EXOSUIT_REBUILD_CAUSES": os.environ.get("UI_FRAMES_CAUSES", "0")}})


def run(gui):
    attached(gui, "Alpha")
    gui.wait("Files rows", lambda s: gui.find(s, "f10.txt", role="4"), 20)
    check_traced(gui)
    time.sleep(1.5)
    snap = gui.snapshot()
    rows = sorted([e for e in snap["elements"] if e.get("role") in ("4", 4) and e["label"].endswith(".txt")],
                  key=lambda e: e["y"])[:40]

    begin(gui, "hover-tree")
    for row in rows:
        hover(gui, row)
        time.sleep(0.06)

    begin(gui, "open-files")
    for name in ("f01.txt", "f02.txt", "f03.txt", "f04.txt", "f05.txt", "f06.txt"):
        target = next((e for e in rows if e["label"] == name), None) or gui.element(name, role="4")
        click(gui, target, count=2)
        time.sleep(0.4)
    gui.wait("six tabs", lambda s: sum(1 for t in tabs(s["state"]) if t.startswith("f0")) >= 6, 10)

    snap = gui.snapshot()
    tab_elements = [e for e in snap["elements"] if e["label"] in ("f01.txt", "f02.txt", "f03.txt", "f04.txt", "f05.txt", "f06.txt")
                    and e["y"] < snap["viewport"]["height"] / 4]
    begin(gui, "hover-tabs")
    for _ in range(3):
        for element in tab_elements + list(reversed(tab_elements)):
            hover(gui, element)
            time.sleep(0.06)

    begin(gui, "switch-tabs")
    for _ in range(12):
        key(gui, "ctrl+tab", 0.15)

    begin(gui, "wheel-tree")
    if rows:
        x = int(rows[0]["x"] + rows[0]["w"] / 2)
        y = int(rows[len(rows) // 2]["y"])
        for notches in (-3, -3, -3, -3, 3, 3, 3, 3):
            wheel(gui, x, y, notches)
            time.sleep(0.12)

    begin(gui, "palette")
    for _ in range(3):
        key(gui, "ctrl+shift+p", 0.3)
        type_keys(gui, "toggle", 0.1)
        for _ in range(3):
            key(gui, "down", 0.12)
        key(gui, "escape", 0.3)

    begin(gui, "sidebar")
    for _ in range(4):
        key(gui, "ctrl+b", 0.4)

    idle(gui, "idle", 4)
    end(gui)
    close_window(gui)


if __name__ == "__main__":
    run_port(run)
