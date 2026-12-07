"""Background syntax validation: a big .hx file whose block comment opens near the top and never closes, viewed at its end.

  open        Open.hx (60k lines), Ctrl+End: the last lines are first coloured alone (from the start state)
  catch-up    caret moves (Left/Right) every 0.1 s while the highlighter validates in 4 ms slices: input -> frame
  after       screenshots; the end of the file must now be drawn in the comment colour, as the top's comment line is
  idle        6 s with nothing pending: editor CPU and wakeups (compare with the same stage on a small file)

    measure.ps1 -Name <run> -Drive editor_catchup"""
import json
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403
from render_cost import _sample, stage, gap  # noqa: E402
from p3_editor import Picture, client_origin, editor_of  # noqa: E402

LINES = 60000
FIXTURE = port_fixture({"workspaces": ["alpha"], "open": "alpha"})


def prepare(out, root, env, exohost):
    with open(os.path.join(out, "fixture", "alpha", "Open.hx"), "w") as f:
        f.write("class Open {\n/* a comment opened near the top, never closed\n")
        for index in range(LINES):
            f.write("\tvar value%d = compute(%d) + 42;\n" % (index, index))


def text_colors(gui, name):
    """Distinct non-background colours in the editor's visible text band (the left 400 px of the pane)."""
    snap = gui.snapshot()
    ed = editor_of(snap)
    pic = Picture(gui.shot(name))
    ox, oy = client_origin(gui)
    panes = [e for e in snap["elements"] if e["role"] == "19" and e["label"] in ("Open.hx", "* Open.hx")]
    pane = panes[0] if panes else None
    if not pane:
        return set()
    bg = pic.px(ox + pane["x"] + pane["w"] - 200, oy + pane["y"] + pane["h"] - 6)
    colors = {}
    for y in range(int(pane["y"]) + 30, int(pane["y"] + pane["h"]) - 20, 3):
        for x in range(int(pane["x"]) + 60, int(pane["x"]) + 460, 2):
            p = pic.px(ox + x, oy + y)
            if sum(abs(a - b) for a, b in zip(p, bg)) > 120:
                key = tuple(v // 16 for v in p)
                colors[key] = colors.get(key, 0) + 1
    return {k for k, n in colors.items() if n > 20}


def run(gui):
    attached(gui, "Alpha")
    check_traced(gui)
    open_file(gui, "Open.hx")
    gui.wait("Open.hx in a tab", lambda s: "Open.hx" in tabs(s["state"]), 30)
    time.sleep(1.0)
    top = text_colors(gui, "top")  # the comment colour (and the class keyword)
    snap = gui.snapshot()
    v = snap["viewport"]
    gui.call("exosuit.ui.activate", {"x": v["width"] * 0.45, "y": v["height"] * 0.3, "button": "left", "count": 1})
    time.sleep(0.3)
    stage(gui, "open-end")
    key(gui, "ctrl+end", 0.4)
    gap(gui, "open-end")
    early = text_colors(gui, "end-early")
    stage(gui, "catch-up")
    for index in range(30):
        key(gui, "left" if index % 2 == 0 else "right", 0.1)
    gap(gui, "catch-up")
    time.sleep(2.0)
    late = text_colors(gui, "end-late")
    stage(gui, "idle")
    time.sleep(6)
    gap(gui, "idle")
    end(gui)
    start, stop = stage_span(gui, "catch-up")
    rendered = frames(gui)
    lat = []
    for kind, tick, _ in gui.marks:
        if kind == "input" and start <= tick < stop:
            r = next((t for t in rendered if t >= tick), None)
            if r:
                lat.append(round((r - tick) * 1000.0 / qpc_frequency(), 1))
    end_recolored = bool(late) and len(late) <= 2 and (len(late) < len(early) or late <= top)
    summary = {"top_colors": len(top), "end_early_colors": len(early), "end_late_colors": len(late),
               "end_late_is_comment_only": len(late) <= 2, "end_late_subset_of_top": bool(late) and late <= top,
               "end_recolored": end_recolored, "catchup_key_ms": lat,
               "catchup_key_max_ms": max(lat) if lat else None, "catchup_key_p50_ms": sorted(lat)[len(lat) // 2] if lat else None}
    gui.results.append({"check": "caret moves while validating draw within 50 ms",
                        "ok": bool(lat) and max(lat) < 50, "summary": summary})
    gui.results.append({"check": "end of file recolored to comment-only after catch-up",
                        "ok": end_recolored, "summary": summary})
    with open(os.path.join(gui.out, "catchup_summary.json"), "w") as fh:
        json.dump(summary, fh, indent=1)
    print(json.dumps(summary), flush=True)
    close_window(gui)


if __name__ == "__main__":
    run_port(run)
