"""Tooltips show while the pointer rests on their anchor and hide once it leaves: an editor tab, the toolbar's Commands
button, and the status bar's items (each status bar tooltip is a TabTooltip under the window's tooltip host, which the
port changed: LiftedTooltipHost, 2839f4bb). Synthetic input over exohost's control plane.

A tooltip is read from the snapshot as the elements that appear near the anchor while it is hovered and were not there
with the pointer away (a multiset of labels, so a tooltip repeating its anchor's text counts too).
  tab         a1.txt's tab: its tooltip names the file's path.
  toolbar     the Commands button.
  status      the cursor ("Ln N, Col M"), indentation ("Spaces: N"), document and branch items; at least three show one.
Screenshots of each tooltip stay in the result folder."""
import os
import re
import sys
import time
from collections import Counter
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403

FIXTURE = port_fixture({"workspaces": ["alpha"], "open": "alpha"})


def labels(snap):
    return Counter((e["label"], e["role"]) for e in snap["elements"] if e["label"] and " fps" not in e["label"])  # the title counts frames


def appeared(snap, base, anchor):
    """Elements of `snap` that `base` does not account for, within 160 px above or below the anchor."""
    extra = labels(snap) - base
    near = []
    for e in snap["elements"]:
        key = (e["label"], e["role"])
        if extra.get(key, 0) > 0 and abs((e["y"] + e["h"] / 2) - (anchor["y"] + anchor["h"] / 2)) < 160:
            near.append(e)
            extra[key] -= 1
    return near


def tooltip(gui, name, anchor, away, required=True, expect=None):
    """Hover `anchor`: a tooltip shows; hover `away`: it hides. Returns whether one showed."""
    gui.call("exosuit.ui.hover", away)
    time.sleep(0.6)
    base = labels(gui.snapshot())
    hover(gui, anchor)
    seen = []

    def shown(s):
        found = appeared(s, base, anchor)
        if expect is not None:
            found = [e for e in found if expect(e)]
        seen[:] = found
        return found

    if required:
        ok = gui.check("%s: hovering shows a tooltip" % name, shown, 4,
                       detail=lambda s: [(e["role"], round(e["y"]), e["label"][:60]) for e in appeared(s, base, anchor)])
    else:
        try:
            gui.wait(name, shown, 4)
            ok = True
        except Failure:
            ok = False
        print("INFO %s: %s" % (name, "tooltip %r" % [e["label"][:60] for e in seen] if ok else "no tooltip"), flush=True)
    if not ok:
        gui.call("exosuit.ui.hover", away)
        return False
    texts = Counter((e["label"], e["role"]) for e in seen)
    gui.shot("tip-" + re.sub(r"[^A-Za-z0-9.]+", "-", name)[:40])
    mark(gui, "pointer away")
    gui.call("exosuit.ui.hover", away)
    gui.check("%s: moving away hides it (%s)" % (name, ", ".join(sorted({t[0][:40] for t in texts}))),
              lambda s: not (texts & (labels(s) - base)), 4,
              detail=lambda s: [k for k in (texts & (labels(s) - base))])
    return True


def run(gui):
    attached(gui, "Alpha")
    check_traced(gui)
    open_file(gui, "a1.txt")
    gui.wait("a1.txt in a tab", lambda s: "a1.txt" in tabs(s["state"]), 15)
    time.sleep(1)
    snap = gui.snapshot()
    view = snap["viewport"]
    away = {"x": view["width"] * 0.45, "y": view["height"] * 0.5}

    begin(gui, "tab")
    tab = next(e for e in gui.find(snap, pattern=r"a1\.txt$") if e["role"] == "18")
    tooltip(gui, "a1.txt's tab", tab, away, expect=lambda e: "fixture" in e["label"] and e["label"].endswith("a1.txt"))

    begin(gui, "toolbar")
    tooltip(gui, "the Commands button", gui.element("Commands"), away)

    begin(gui, "status")
    snap = gui.snapshot()
    bar = sorted([e for e in snap["elements"] if e["label"] and e["y"] > view["height"] - 34 and e["h"] < 34],
                 key=lambda e: e["x"])
    print("status bar items: %r" % [(e["role"], e["label"][:40]) for e in bar], flush=True)
    shown, tried = 0, set()
    for pattern, required in ((r"^Ln \d+, Col \d+", True), (r"^(Spaces|Tab Size|Tabs)", True), (r"a1\.txt", False),
                              (r"w6-gui|main|ml-1205", False), (r"open$", False)):
        hits = [e for e in bar if re.search(pattern, e["label"]) and e["label"] not in tried]
        if not hits:
            print("INFO no status bar item matches %s" % pattern, flush=True)
            continue
        tried.add(hits[0]["label"])
        if tooltip(gui, "status bar '%s'" % hits[0]["label"][:30], hits[0], away, required=required):
            shown += 1
    record_ok = shown >= 3
    gui.results.append({"check": "at least three status bar items show a tooltip", "ok": record_ok,
                        "note": "%d showed one" % shown, "at": round(time.monotonic() - gui.started, 1)})
    print(("PASS " if record_ok else "FAIL ") + "at least three status bar items show a tooltip -- %d" % shown, flush=True)
    gui._save()
    idle(gui, "idle", 2)
    end(gui)
    close_window(gui)


if __name__ == "__main__":
    run_port(run)
