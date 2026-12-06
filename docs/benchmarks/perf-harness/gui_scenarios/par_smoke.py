"""The parallel-instances smoke scenario (instances.py): one window does a little of everything, over its own exohost's
control plane only (synthetic input), so several instances can run it at once.

  attached   the window attaches to workspace Alpha (the time is written to marks.json for instances.py)
  open       `exosuitctl open a1.txt:2` through the instance's own exohost: the tab opens
  type       Ctrl+End, a line naming this window's pid, Ctrl+S: the file on disk has it
  terminal   Workbench > New terminal, `echo par-echo-<pid>`, Enter: the output line shows
  snapshot   exosuit.ui.snapshot answers with labelled elements (written to snapshot.json)"""
import json
import re
import os
import subprocess
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sweep_common import *  # noqa: F401,F403
from gui_driver import qpc  # noqa: E402

FIXTURE = {"workspaces": ["alpha"], "open": "alpha", "appArgs": ["--open-workbench"]}
# The checkout whose exosuitctl runs: the one instances.py started the editor from (PAR_ROOT), else the harness's own.
ROOT = os.environ.get("PAR_ROOT") or os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", ".."))


def exosuitctl(gui, *arguments, timeout=30):
    done = subprocess.run([sys.executable, os.path.join(ROOT, "scripts", "exohost.py"), "--ctl", "--instance", gui.instance, *arguments],
                          capture_output=True, text=True, timeout=timeout)
    print("exosuitctl %s -> %d %s%s" % (" ".join(arguments), done.returncode, done.stdout.strip()[:200], done.stderr.strip()[:200]), flush=True)
    return done


def tab_names(s):
    return [t["title"].replace("\\", "/").split("/")[-1] for p in s["state"]["panes"] for t in p["tabs"]]


def run(gui):
    fixture = os.path.join(os.path.dirname(gui.out), "fixture")
    attached(gui, "Alpha")
    with open(os.path.join(gui.out, "marks.json"), "w") as f:
        json.dump({"attached_qpc": qpc()}, f)
    gui.check("attached to Alpha", lambda s: True, 1)

    gui.step("open a file with exosuitctl")
    target = os.path.join(fixture, "alpha", "a1.txt")
    opened = exosuitctl(gui, "open", target + ":2")
    gui.check("exosuitctl open exits 0", lambda s: opened.returncode == 0, 1, detail=lambda s: opened.stderr)
    gui.check("a1.txt is open in a tab", lambda s: "a1.txt" in tab_names(s) and (active_title(s["state"]) or "").endswith("a1.txt"), 15,
              detail=tab_names)

    gui.step("type and save")
    token = "par-typed-%d" % gui.pid
    # Click into the editor as a person would, then Ctrl+End until the status bar's caret is on the last line (the file
    # ends in a newline: line 4).
    gui.click(gui.element(pattern=r"^editor:", timeout=10))
    gui.check("the editor has keyboard focus", lambda s: s["focus"].startswith("editor:"), 5, detail=lambda s: s["focus"])
    def caret_line(s):
        found = [e["label"] for e in s["elements"] if re.match(r"^Ln \d+, Col \d+", e["label"])]
        return int(re.match(r"^Ln (\d+)", found[0]).group(1)) if found else None
    for attempt in range(10):
        gui.chord("ctrl+end")
        try:
            gui.wait("caret on the last line", lambda s: caret_line(s) == 4, 1.5)
            break
        except Failure:
            pass
    gui.check("Ctrl+End puts the caret on the last line", lambda s: caret_line(s) == 4, 1, detail=caret_line)
    gui.chord("enter")
    gui.type_text(token)
    gui.chord("ctrl+s")

    def saved(_):
        try:
            return token in open(target, encoding="utf-8").read()
        except OSError:
            return False
    gui.check("the typed line is saved to a1.txt", saved, 10, detail=lambda s: (open(target, encoding="utf-8").read()[-200:], tab_names(s)))

    gui.step("terminal echo")
    show_workbench(gui)
    before = terminal_ids(gui.state())
    gui.click(gui.element("New terminal", role="1", timeout=20))
    fresh_terminal(gui, before, "New terminal adds a terminal", 30)
    gui.check("the terminal tab is in front", lambda s: (active_tab(s["state"]) or {}).get("kind") == "terminal", 15,
              detail=lambda s: s["state"]["panes"])
    gui.check("the shell prints its prompt", lambda s: "PS " in terminal_shown(s["state"]) or ">" in terminal_shown(s["state"]), 40,
              detail=lambda s: terminal_shown(s["state"])[-300:])
    v = gui.snapshot()["viewport"]
    gui.call("exosuit.ui.activate", {"x": v["width"] * 0.6, "y": v["height"] * 0.5, "button": "left", "count": 1})
    time.sleep(0.5)
    echo = "par-echo-%d" % gui.pid
    gui.type_text("echo " + echo)
    gui.chord("enter")
    gui.check("the echoed line shows", lambda s: terminal_shown(s["state"]).count(echo) >= 2, 20,
              detail=lambda s: terminal_shown(s["state"])[-300:])

    gui.step("snapshot")
    snap = gui.snapshot()
    with open(os.path.join(gui.out, "snapshot.json"), "w") as f:
        json.dump(snap, f)
    gui.check("the snapshot lists labelled elements", lambda s: len(snap.get("elements", [])) > 10, 1,
              detail=lambda s: len(snap.get("elements", [])))


if __name__ == "__main__":
    main(run)
