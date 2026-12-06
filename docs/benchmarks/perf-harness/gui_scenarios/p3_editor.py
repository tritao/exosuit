"""The editor pane's geometry after the port to haxeon main, which removed layout feedback (0a8e039a9) and
willEditRetained (606e0b9a1): the pane now settles its source size, scroll, caret reveal and minimap on the next frame
(c6c97579, 4d43ec88, b9c3a603). Synthetic input over exohost's control plane; the window may stay behind others.

The snapshot gives the editor's content element (`editor:<n>`, role 5) with its bounds: its size is the shaped source's
and its position moves with the scroll offset. The status bar gives "Ln N, Col M". The minimap is not labelled, so its
checks read the window's pixels (PrintWindow).

  grow-lines   short.txt (40 lines), Ctrl+End, Enter x30, "BOTTOM": the content grows and the caret line stays in view.
  grow-width   220 more characters on that line: the content gets wider, scrolls to show the caret, and a horizontal
               scrollbar shows; Home scrolls back to column 1.
  reveal       long.txt (400 lines) from the top, Down to the last visible line, then Enter x6 and "TYPED": the caret
               stays in view (the reveal now lands one frame later).
  minimap      long.txt's minimap is drawn at the editor's right edge, in the first frames of the newly built pane, after
               the right panel is hidden (the editor gets wider) and shown again, and after a tab switch.
  overlay      the pointer on the minimap fades its viewport overlay in; Page Down moves it; the pointer on the text
               fades it out again.
  idle-reveal  with no further input after one key, the reveal still lands: Ctrl+Home from a scrolled long.txt, one Down
               past the last visible line, Ctrl+End. TextField's onLayoutResolved runs after the frame's layout, and a
               layout it asks for is dropped on haxeon main (HAXEON-REQUESTS G-CB), so a jump made there must not
               wait for the next input.
  wrap-anchor  wrap.txt (uniform long lines), scrolled to its middle by the wheel, the caret on the second visible line:
               Alt+Z (word wrap) keeps the top line in view, and Alt+Z again brings back the old offset, with no other
               input.
  resize       the window is made narrower: the app's viewport must follow (known haxeon bug R-GUI1, nativekit
               window-filling surfaces keep their first logical size).
Screenshots of each stage stay in the result folder."""
import ctypes
import ctypes.wintypes as wt
import os
import re
import struct
import sys
import time
import zlib
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403

SHORT_LINES, LONG_LINES, WRAP_LINES = 40, 400, 300


def prepare(out, root, env, exohost):
    folder = os.path.join(out, "fixture", "alpha")
    with open(os.path.join(folder, "short.txt"), "w") as f:
        for index in range(1, SHORT_LINES + 1):
            f.write("line %d of a short file\n" % index)
    with open(os.path.join(folder, "long.txt"), "w") as f:
        for index in range(1, LONG_LINES + 1):
            f.write("line %d of a long file for scrolling and the minimap overview\n" % index)
    with open(os.path.join(folder, "wrap.txt"), "w") as f:
        for index in range(1, WRAP_LINES + 1):
            f.write("wrap %03d " % index + "lorem ipsum dolor sit amet " * 20 + "\n")


FIXTURE = port_fixture({"workspaces": ["alpha"], "open": "alpha"})


# ---- what the window reports ------------------------------------------------------------------------------------------
def editor_of(snap):
    """The active editor's content element (the one that has the focus, else the first)."""
    hits = [e for e in snap["elements"] if re.match(r"^editor:\d+$", e["label"])]
    focus = snap.get("focus")
    for e in hits:
        if e["label"] == focus:
            return e
    return hits[0] if hits else None


def pane_of(snap, title):
    """The editor pane's container (role 19) labelled with the document's title."""
    hits = [e for e in snap["elements"] if e["label"] in (title, "* " + title) and e["role"] == "19"]
    return hits[0] if hits else None


def caret(snap):
    label = label_of(snap, r"^Ln \d+, Col \d+")
    if not label:
        return None
    m = re.match(r"^Ln (\d+), Col (\d+)", label)
    return int(m.group(1)), int(m.group(2))


def caret_visible(snap, lines, title):
    """Whether the status bar's caret line lies inside the pane's visible text area."""
    ed, pane, at = editor_of(snap), pane_of(snap, title), caret(snap)
    if not ed or not pane or not at:
        return False
    pitch = ed["h"] / float(lines)
    top = ed["y"] + (at[0] - 1) * pitch
    return top >= pane["y"] - 1 and top + pitch <= pane["y"] + pane["h"] + 1


def hscroll(snap):
    return [e for e in snap["elements"] if e["label"] == "Horizontal scroll position"]


# ---- pixels -----------------------------------------------------------------------------------------------------------
class Picture:
    """A PNG gui_driver wrote (RGB, filter 0 on every row)."""

    def __init__(self, path):
        data = open(path, "rb").read()
        pos, idat = 8, b""
        while pos < len(data):
            length, tag = struct.unpack(">I4s", data[pos:pos + 8])
            body = data[pos + 8:pos + 8 + length]
            if tag == b"IHDR":
                self.w, self.h = struct.unpack(">II", body[:8])
            elif tag == b"IDAT":
                idat += body
            pos += 12 + length
        self.raw = zlib.decompress(idat)
        self.row = self.w * 3 + 1

    def px(self, x, y):
        i = int(y) * self.row + 1 + int(x) * 3
        return self.raw[i], self.raw[i + 1], self.raw[i + 2]

    def lit_columns(self, x0, x1, y0, y1, background, threshold=40):
        """Columns in [x0, x1) holding a pixel that differs from `background` by more than `threshold`."""
        out = []
        for x in range(max(0, int(x0)), min(self.w, int(x1))):
            for y in range(max(0, int(y0)), min(self.h, int(y1)), 2):
                p = self.px(x, y)
                if sum(abs(a - b) for a, b in zip(p, background)) > threshold:
                    out.append(x)
                    break
        return out

    def mean(self, x0, x1, y0, y1):
        total, count = 0, 0
        for y in range(int(y0), int(y1), 2):
            for x in range(int(x0), int(x1), 2):
                total += sum(self.px(x, y))
                count += 1
        return total / max(1, count)


def client_origin(gui):
    """Where the client area starts inside the captured window image (window rect -> client point 0,0)."""
    window, point = wt.RECT(), wt.POINT(0, 0)
    ctypes.windll.user32.GetWindowRect(gui.window(), ctypes.byref(window))
    ctypes.windll.user32.ClientToScreen(gui.window(), ctypes.byref(point))
    return point.x - window.left, point.y - window.top


def minimap_columns(gui, name, title):
    """(lit columns of the pane's right 190 px in client coordinates, the pane, the picture), from a fresh capture. The
    fixture's text ends left of that band."""
    snap = gui.snapshot()
    pane = pane_of(snap, title)
    pic = Picture(gui.shot(name))
    ox, oy = client_origin(gui)
    if not pane:
        return [], None, pic
    left, right = pane["x"] + pane["w"] - 190, pane["x"] + pane["w"]
    top = pane["y"] + 30
    background = pic.px(ox + right - 30, oy + pane["y"] + pane["h"] - 6)
    cols = pic.lit_columns(ox + left, ox + right, oy + top, oy + top + 120, background)
    return [c - ox for c in cols], pane, pic


def minimap_at_right(gui, name, title):
    """The minimap's lit columns sit in the pane's right 120 px (the text of these files ends far to the left)."""
    cols, pane, _ = minimap_columns(gui, name, title)
    if not cols or not pane:
        return False, "no minimap pixels in the right part of the pane"
    right = pane["x"] + pane["w"]
    ok = min(cols) >= right - 120 and max(cols) <= right
    return ok, "minimap columns %d-%d, pane right edge %d" % (min(cols), max(cols), right)


def span(rows):
    return "%d-%d" % (min(rows), max(rows)) if rows else "none"


def record(gui, name, ok, note=""):
    gui.results.append({"check": name, "ok": bool(ok), "note": note, "at": round(time.monotonic() - gui.started, 1)})
    print(("PASS " if ok else "FAIL ") + name + (" -- " + note if note else ""), flush=True)
    gui._save()


def resize(gui, width, height):
    rect = wt.RECT()
    ctypes.windll.user32.GetWindowRect(gui.window(), ctypes.byref(rect))
    ctypes.windll.user32.SetWindowPos(gui.window(), 0, rect.left, rect.top, int(width), int(height), 0x0004 | 0x0010)
    return rect.right - rect.left, rect.bottom - rect.top


def run(gui):
    attached(gui, "Alpha")
    check_traced(gui)
    open_file(gui, "short.txt")
    gui.wait("short.txt in a tab", lambda s: "short.txt" in tabs(s["state"]), 15)
    gui.check("the status bar shows the caret of short.txt", lambda s: caret(s) == (1, 1), 8)
    first = gui.wait("the editor content", editor_of, 8)

    begin(gui, "grow-lines")
    key(gui, "ctrl+end", 0.3)
    for _ in range(30):
        key(gui, "enter", 0.05)
    type_keys(gui, "BOTTOM", 0.05)
    lines = SHORT_LINES + 1 + 30
    gui.check("new lines grow the content", lambda s: editor_of(s)["h"] > first["h"] + 300, 4,
              detail=lambda s: (editor_of(s), first))
    gui.check("the caret is on the last line (Ln %d, Col 7)" % lines, lambda s: caret(s) == (lines, 7), 4,
              detail=lambda s: caret(s))
    gui.check("typing at the bottom keeps the caret line in view", lambda s: caret_visible(s, lines, "short.txt"), 4,
              detail=lambda s: (editor_of(s), pane_of(s, "short.txt"), caret(s)))
    gui.shot("grow-lines")

    begin(gui, "grow-width")
    gui.type_text(" wide-" + "W" * 220)
    gui.check("a long line widens the content", lambda s: editor_of(s)["w"] > first["w"] + 600, 4,
              detail=lambda s: (editor_of(s), first))
    gui.check("the content scrolls left to show the caret at the line's end",
              lambda s: editor_of(s)["x"] < first["x"] - 300 and caret(s) == (lines, 233), 4,
              detail=lambda s: (editor_of(s), caret(s)))
    gui.check("a horizontal scrollbar shows", lambda s: hscroll(s), 4)
    gui.shot("grow-width")
    key(gui, "home", 0.3)
    gui.check("Home scrolls back to column 1", lambda s: abs(editor_of(s)["x"] - first["x"]) < 2 and caret(s) == (lines, 1), 4,
              detail=lambda s: (editor_of(s), caret(s)))

    begin(gui, "reveal")
    open_file(gui, "long.txt")
    gui.wait("long.txt in a tab", lambda s: "long.txt" in tabs(s["state"]) and caret(s) == (1, 1), 15)
    # A newly built pane places its minimap in its first layout (c6c97579): look before anything else happens.
    ok, note = minimap_at_right(gui, "minimap-new-pane", "long.txt")
    record(gui, "a newly opened pane draws its minimap at the right edge", ok, note)
    snap = gui.snapshot()
    ed, pane = editor_of(snap), pane_of(snap, "long.txt")
    long_top = ed["y"]
    pitch = ed["h"] / float(LONG_LINES)
    visible = int((pane["y"] + pane["h"] - ed["y"]) / pitch) - 1
    for _ in range(visible - 1):
        key(gui, "down", 0.02)
    time.sleep(0.4)
    gui.check("Down to the last visible line keeps it in view", lambda s: caret_visible(s, LONG_LINES, "long.txt"), 4,
              detail=lambda s: (editor_of(s), caret(s)))
    for _ in range(6):
        key(gui, "enter", 0.1)
    type_keys(gui, "TYPED", 0.05)
    gui.check("Enter and typing at the bottom keep the caret in view (Ln %d)" % (visible + 6),
              lambda s: caret(s) == (visible + 6, 6) and caret_visible(s, LONG_LINES + 6, "long.txt"), 4,
              detail=lambda s: (editor_of(s), caret(s)))
    gui.shot("reveal")
    key(gui, "ctrl+z", 0.2)
    key(gui, "ctrl+home", 0.3)

    begin(gui, "minimap")
    ok, note = minimap_at_right(gui, "minimap", "long.txt")
    record(gui, "the minimap sits at the editor's right edge", ok, note)
    before = pane_of(gui.snapshot(), "long.txt")
    gui.click(gui.element("Toggle Right Panel", role="1"))
    gui.wait("the editor got wider", lambda s: pane_of(s, "long.txt")["w"] > before["w"] + 100, 5)
    time.sleep(0.3)
    ok, note = minimap_at_right(gui, "minimap-wide", "long.txt")
    record(gui, "with the right panel hidden, the minimap follows the editor's new right edge", ok, note)
    gui.click(gui.element("Toggle Right Panel", role="1"))
    gui.wait("the editor narrowed again", lambda s: abs(pane_of(s, "long.txt")["w"] - before["w"]) < 2, 5)
    time.sleep(0.3)
    ok, note = minimap_at_right(gui, "minimap-narrow", "long.txt")
    record(gui, "with the right panel back, the minimap is at the right edge again", ok, note)
    gui.click(gui.element(pattern=r"short\.txt$", role="18"))
    gui.wait("short.txt shown", lambda s: pane_of(s, "short.txt"), 5)
    ok, note = minimap_at_right(gui, "minimap-tab-switch", "short.txt")
    record(gui, "after a tab switch the minimap is at the right edge", ok, note)
    gui.click(gui.element(pattern=r"long\.txt$", role="18"))
    gui.wait("long.txt shown", lambda s: pane_of(s, "long.txt"), 5)

    begin(gui, "overlay")
    cols, pane, rest = minimap_columns(gui, "overlay-before", "long.txt")
    if not cols:
        record(gui, "the minimap overlay fades in on hover", False, "no minimap found")
    else:
        ox, oy = client_origin(gui)
        x0, x1 = min(cols), max(cols) + 1

        def band(picture):
            """Rows of the minimap that `picture` shows brighter than before the hover: the viewport overlay."""
            rows = []
            for y in range(int(pane["y"]), int(pane["y"] + pane["h"]) - 2):
                if picture.mean(ox + x0, ox + x1, oy + y, oy + y + 1) - rest.mean(ox + x0, ox + x1, oy + y, oy + y + 1) > 3:
                    rows.append(y)
            return rows
        gui.call("exosuit.ui.hover", {"x": (x0 + x1) / 2, "y": pane["y"] + pane["h"] - 40})
        time.sleep(0.6)
        shown = band(Picture(gui.shot("overlay-hover")))
        record(gui, "the minimap overlay fades in on hover", len(shown) >= 10,
               "overlay rows %s" % (span(shown),))
        key(gui, "pagedown", 0.2)
        key(gui, "pagedown", 0.2)
        key(gui, "pagedown", 0.4)
        moved = band(Picture(gui.shot("overlay-pagedown")))
        record(gui, "Page Down moves the overlay down the minimap (the node repaints)",
               shown and moved and min(moved) > min(shown) + 20,
               "overlay rows %s -> %s" % (span(shown), span(moved)))
        gui.call("exosuit.ui.hover", {"x": pane["x"] + 200, "y": pane["y"] + 200})
        time.sleep(1.5)
        gone = band(Picture(gui.shot("overlay-left")))
        record(gui, "the overlay fades out once the pointer leaves", len(gone) < 3, "%d bright rows left" % len(gone))

    begin(gui, "idle-reveal")
    # Each check below follows one key and then sends nothing: the snapshots it polls are reads.
    key(gui, "ctrl+home")
    gui.check("Ctrl+Home from a scrolled editor, then idle: the content is back at the top",
              lambda s: caret(s) == (1, 1) and abs(editor_of(s)["y"] - long_top) < 2, 3,
              detail=lambda s: (editor_of(s), caret(s), long_top))
    for _ in range(visible - 1):
        key(gui, "down", 0.02)
    time.sleep(0.5)
    before = editor_of(gui.snapshot())["y"]
    key(gui, "down")
    gui.check("one Down past the last visible line, then idle: the content scrolls to show it",
              lambda s: caret(s) == (visible + 1, 1) and editor_of(s)["y"] < before - pitch * 0.5
              and caret_visible(s, LONG_LINES, "long.txt"), 3,
              detail=lambda s: (editor_of(s), caret(s), before))
    key(gui, "ctrl+end")
    gui.check("Ctrl+End, then idle: the content scrolls to the end",
              lambda s: caret(s)[0] >= LONG_LINES and editor_of(s)["y"] < long_top - (LONG_LINES - visible) * pitch * 0.8, 3,
              detail=lambda s: (editor_of(s), caret(s), long_top))
    gui.shot("idle-reveal")
    key(gui, "ctrl+home", 0.5)

    begin(gui, "wrap-anchor")
    open_file(gui, "wrap.txt")
    gui.wait("wrap.txt in a tab", lambda s: "wrap.txt" in tabs(s["state"]) and caret(s) == (1, 1), 15)
    time.sleep(0.5)
    snap = gui.snapshot()
    ed, pane = editor_of(snap), pane_of(snap, "wrap.txt")
    top, h0 = ed["y"], ed["h"]
    wrap_pitch = h0 / float(WRAP_LINES)
    wheel(gui, ed["x"] + 200, top + 200, -15)
    gui.check("the wheel scrolls the editor", lambda s: top - editor_of(s)["y"] > 10 * wrap_pitch, 3,
              detail=lambda s: (editor_of(s), top))
    scrolled = top - editor_of(gui.snapshot())["y"]
    if scrolled < 10 * wrap_pitch:
        for _ in range(5):
            key(gui, "pagedown", 0.2)
        time.sleep(0.5)
        scrolled = top - editor_of(gui.snapshot())["y"]
    # The caret on the second visible line, so a caret reveal after the toggle has nothing to do.
    mark(gui, "click wrap.txt second visible line")
    gui.call("exosuit.ui.activate", {"x": ed["x"] + 60, "y": top + wrap_pitch * 1.5, "button": "left", "count": 1})
    time.sleep(0.5)
    at = caret(gui.snapshot())
    if scrolled < 10 * wrap_pitch or not at:
        record(gui, "word wrap keeps the top line (setup)", False, "wheel scrolled %.0f px, caret %s" % (scrolled, at))
    else:
        first_line = int(scrolled / wrap_pitch) + 1

        def anchored(s):
            e = editor_of(s)
            ratio = e["h"] / h0
            return ratio > 2 and abs((top - e["y"]) / scrolled - ratio) < ratio * 0.25

        key(gui, "alt+z")
        gui.check("Alt+Z in an idle editor wraps and keeps line %d at the top" % first_line, anchored, 3,
                  detail=lambda s: (editor_of(s), caret(s), top, scrolled, h0))
        gui.shot("wrap-on")
        key(gui, "alt+z")
        gui.check("Alt+Z again unwraps and keeps the old offset",
                  lambda s: abs(editor_of(s)["h"] - h0) < 2 and abs((top - editor_of(s)["y"]) - scrolled) < 2 * wrap_pitch, 3,
                  detail=lambda s: (editor_of(s), caret(s), top, scrolled))
        gui.shot("wrap-off")

    begin(gui, "resize")
    width, height = resize(gui, 900, 700)
    try:
        gui.check("the app's viewport follows a window resize", lambda s: s["viewport"]["width"] < 1000, 3,
                  detail=lambda s: s["viewport"], known_bug="R-GUI1 (nativekit: window-filling surface keeps its first logical size)")
        gui.shot("resized")
    finally:
        resize(gui, width, height)
    time.sleep(0.5)
    end(gui)
    close_window(gui)


if __name__ == "__main__":
    run_port(run)
