"""A source plugin in the real editor (instances.py; synthetic input only): the window starts with --plugin= naming a copy
of plugins/example, which the editor compiles and loads at startup, and an edit of the copy's source reaches the running
plugin without a restart.

  loaded     the example's status item "Example Ready" shows (its activate ran in the compiled module)
  reload     the copy's documentChanged also sets that item to "Example Reloaded"; typing in notes.txt (the document active
             when the plugin activated, which its onDocumentChanged follows) shows it once the background compile is
             published (a body patch of the loaded module)
The copy lives under build/plugin-reload[-<instance>] in the checkout the editor runs from; gui_fixture.py makes it new each run."""
import hashlib
import os
import shutil
import subprocess
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from sweep_common import *  # noqa: F401,F403
from gui_driver import Failure  # noqa: E402

ROOT = os.environ.get("PAR_ROOT") or os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", ".."))
# One copy per instance: instances.py runs several instances of one checkout at once, each with its own exohost home
# (the fixture and the scenario both see it); a run without instances.py has one copy.
_HOME = os.environ.get("EXOSUIT_EXOHOST_HOME") if os.environ.get("PAR_ROOT") else None
PLUGIN = os.path.join(ROOT, "build", "plugin-reload" + ("-" + hashlib.sha1(_HOME.encode("utf-8")).hexdigest()[:10] if _HOME else ""))
# The example's activate decorates the active document, so a document is open before --plugin loads it: notes.txt beside
# the copy (an argument before the workspace's, which the fixture appends). The manifest path takes forward slashes:
# PluginManifest finds the plugin's folder by the last "/".
FIXTURE = {"workspaces": ["alpha"], "open": "alpha", "appArgs": ["--open-workbench", "--plugin=" + os.path.join(PLUGIN, "plugin.conf").replace(os.sep, "/"),
                                                                 os.path.join(PLUGIN, "notes.txt")]}


def fresh_copy():
    shutil.rmtree(PLUGIN, ignore_errors=True)
    os.makedirs(PLUGIN, exist_ok=True)
    for name in ("plugin.conf", "Main.hx"):
        shutil.copy(os.path.join(ROOT, "plugins", "example", name), os.path.join(PLUGIN, name))
    with open(os.path.join(PLUGIN, "notes.txt"), "w") as f:
        f.write("plugin reload notes" + chr(10))


def labels(s):
    return [e["label"] for e in s.get("elements", [])]


def run(gui):
    attached(gui, "Alpha")
    gui.step("the plugin compiled and loaded at startup")
    gui.check("status item 'Example Ready' shows", lambda s: any("Example Ready" in l for l in labels(s)), 30,
              detail=lambda s: [l for l in labels(s) if "Example" in l or "plugin" in l.lower()][:20])

    gui.step("bring back the document the plugin subscribed to (the active one when it activated)")
    target = os.path.join(PLUGIN, "notes.txt")
    opened = subprocess.run([sys.executable, os.path.join(ROOT, "scripts", "exohost.py"), "--ctl", "--instance", gui.instance,
                             "open", target + ":1"], capture_output=True, text=True, timeout=30)
    gui.check("exosuitctl open exits 0", lambda s: opened.returncode == 0, 1, detail=lambda s: opened.stderr)
    gui.check("notes.txt is the active tab", lambda s: (active_title(s["state"]) or "").endswith("notes.txt"), 15)
    gui.click(gui.element(pattern=r"^editor:", timeout=10))

    gui.step("edit the plugin's source: a body patch")
    source = os.path.join(PLUGIN, "Main.hx")
    text = open(source, encoding="utf-8").read()
    old = 'Editor.setPanelText("status", text);'
    if old not in text:
        raise Failure("plugins/example/Main.hx no longer has %r" % old)
    with open(source, "w", encoding="utf-8", newline="") as f:
        f.write(text.replace(old, old + ' Editor.setStatusItemText("mode", "Example Reloaded");'))
    edited = time.monotonic()
    shown = None
    while time.monotonic() - edited < 45:
        gui.type_text("x")
        try:
            gui.wait("Example Reloaded", lambda s: any("Example Reloaded" in l for l in labels(s)), 2.0)
            shown = round(time.monotonic() - edited, 1)
            break
        except Failure:
            pass
    print("reload visible after %s s" % shown, flush=True)
    gui.check("the edited plugin runs without a restart", lambda s: any("Example Reloaded" in l for l in labels(s)), 1,
              detail=lambda s: [l for l in labels(s) if "Example" in l or "lugin" in l or "rror" in l or "x" == l[:1]][:30])


if __name__ == "scenario":  # gui_fixture.py, before the editor starts: a fresh copy, never the edited one of an earlier run
    fresh_copy()

if __name__ == "__main__":
    main(run)
