"""A large paste into an editor document: Ctrl+V of N MiB (EDITOR_PASTE_MIB, default 10) of code-like text, lines of
about 80 characters, into an empty .hx file. The text goes on the system clipboard first (the user's own clipboard text
is put back at the end), then the editor gets Ctrl+V through exohost's control plane, the path a user's paste takes.

  type-before  10 characters typed 0.1 s apart into the empty file: input -> frame before the paste
  paste        Ctrl+V; the stage ends when the status bar shows the caret on the pasted text's last line
               ("paste_visible_s": Ctrl+V -> the window reports it, then the next rendered frame)
  type-after   right after: 20 characters typed 0.1 s apart; the first one's input -> frame is "responsive again"
  idle-after   5 s with no input: work the paste left behind (tokenizing, language server, search, autosave)
  undo, redo   Ctrl+Z / Ctrl+Y of the paste, each until the caret is back
  save         Ctrl+S; until the file on disk has the pasted size

Per stage: editor and other processes' CPU, frame interval max (stalls), the editor's working set peak and after
(psutil, sampled every 50 ms by a thread that does not touch the window).

    measure.ps1 -Name <run> -Drive editor_paste -DriveSeconds 115    then: python editor_paste_report.py runs/<run>"""
import ctypes
import ctypes.wintypes as wt
import json
import os
import re
import sys
import threading
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403
from render_cost import _sample, stage, gap  # noqa: E402

try:
    import psutil
except ImportError:
    psutil = None

MIB = float(os.environ.get("EDITOR_PASTE_MIB", "10"))
FILE = "paste.hx"
FIXTURE = port_fixture({"workspaces": ["alpha"], "open": "alpha"})


def payload(mib):
    """Haxe-like lines of 70-90 characters, CRLF as the Windows clipboard has them, about `mib` MiB."""
    words = ["value", "count", "buffer", "layout", "render", "index", "result", "offset", "glyph", "frame"]
    out, size, n = [], 0, 0
    target = int(mib * 1024 * 1024)
    while size < target:
        w = words[n % 10]
        if n % 7 == 0:
            line = "\tpublic function %s%d(a:Int, b:String):Bool { return a > %d && b.length < %d; }" % (w, n, n % 97, n % 31)
        elif n % 7 == 3:
            line = "\t\t// %s %d: a comment line that explains what the %s code below does here" % (w, n, w)
        else:
            line = "\t\tvar %s%d = %s(%d, \"%s text %d\") + Std.int(%d * 1.5); // tail %d" % (w, n, w, n % 13, w, n, n % 1000, n)
        out.append(line)
        size += len(line) + 2
        n += 1
    return "\r\n".join(out) + "\r\n", n


# ---- clipboard (CF_UNICODETEXT) ----------------------------------------------------------------------------------------
u32, k32 = ctypes.windll.user32, ctypes.windll.kernel32
u32.OpenClipboard.argtypes = [wt.HWND]
u32.GetClipboardData.restype = ctypes.c_void_p
u32.SetClipboardData.argtypes = [wt.UINT, ctypes.c_void_p]
u32.SetClipboardData.restype = ctypes.c_void_p
k32.GlobalAlloc.restype = ctypes.c_void_p
k32.GlobalAlloc.argtypes = [wt.UINT, ctypes.c_size_t]
k32.GlobalLock.restype = ctypes.c_void_p
k32.GlobalLock.argtypes = [ctypes.c_void_p]
k32.GlobalUnlock.argtypes = [ctypes.c_void_p]


def _open():
    for _ in range(50):
        if u32.OpenClipboard(None):
            return
        time.sleep(0.05)
    raise Failure("the clipboard stays open in another program")


def clipboard_text():
    _open()
    try:
        handle = u32.GetClipboardData(13)
        if not handle:
            return None
        p = k32.GlobalLock(handle)
        try:
            return ctypes.wstring_at(p)
        finally:
            k32.GlobalUnlock(handle)
    finally:
        u32.CloseClipboard()


def set_clipboard(text):
    data = text.encode("utf-16-le") + b"\0\0"
    _open()
    try:
        u32.EmptyClipboard()
        handle = k32.GlobalAlloc(0x0002, len(data))
        p = k32.GlobalLock(handle)
        ctypes.memmove(p, data, len(data))
        k32.GlobalUnlock(handle)
        if not u32.SetClipboardData(13, handle):
            raise Failure("SetClipboardData failed")
    finally:
        u32.CloseClipboard()


# ---- the run ---------------------------------------------------------------------------------------------------------
def prepare(out, root, env, exohost):
    with open(os.path.join(out, "fixture", "alpha", FILE), "w") as f:
        f.write("")


def caret(snap):
    for e in snap["elements"]:
        m = re.match(r"^Ln (\d+), Col (\d+)", e["label"])
        if m:
            return int(m.group(1)), int(m.group(2))
    return None


class Memory(threading.Thread):
    """The editor's working set every 50 ms: peak per stage name (set from outside)."""

    def __init__(self, pid):
        super().__init__(daemon=True)
        self.proc = psutil.Process(pid) if psutil else None
        self.stage, self.peaks, self.last, self.stop = "start", {}, {}, False

    def run(self):
        while not self.stop and self.proc:
            try:
                ws = self.proc.memory_info().rss
            except psutil.Error:
                return
            self.peaks[self.stage] = max(self.peaks.get(self.stage, 0), ws)
            self.last[self.stage] = ws
            time.sleep(0.05)


def first_frame_after(gui, tick, timeout=60):
    end_at = time.monotonic() + timeout
    while time.monotonic() < end_at:
        r = next((t for t in frames(gui) if t >= tick), None)
        if r is not None:
            return r
        time.sleep(0.01)
    return None


def latencies(gui, name):
    """input -> next rendered frame (ms) for each input mark of stage `name`."""
    start, stop = stage_span(gui, name)
    rendered = frames(gui)
    out = []
    for kind, tick, _ in gui.marks:
        if kind == "input" and start <= tick < stop:
            r = next((t for t in rendered if t >= tick), None)
            out.append(round((r - tick) * 1000.0 / qpc_frequency(), 1) if r else None)
    return out


def max_interval(gui, name):
    start, stop = stage_span(gui, name)
    ticks = [t for t in frames(gui) if start <= t <= stop]
    gaps = [(b - a) * 1000.0 / qpc_frequency() for a, b in zip(ticks, ticks[1:])]
    return round(max(gaps), 1) if gaps else None


def run(gui):
    saved = clipboard_text()
    text, lines = payload(MIB)
    memory = Memory(gui.pid)
    summary = {"mib": MIB, "chars": len(text), "lines": lines}
    try:
        attached(gui, "Alpha")
        check_traced(gui)
        open_file(gui, FILE)
        gui.wait(FILE + " in a tab", lambda s: FILE in tabs(s["state"]), 20)
        gui.check("the caret is in " + FILE, lambda s: caret(s) == (1, 1), 10)
        snap = gui.snapshot()
        v = snap["viewport"]
        gui.call("exosuit.ui.activate", {"x": v["width"] * 0.45, "y": v["height"] * 0.3, "button": "left", "count": 1})
        time.sleep(1.0)
        set_clipboard(text)
        memory.start()
        time.sleep(0.5)

        memory.stage = "type-before"
        stage(gui, "type-before")
        type_keys(gui, "// before", 0.1)
        gap(gui, "type-before")
        key(gui, "ctrl+a", 0.2)  # the typed text is replaced by the paste: the file holds exactly the payload

        memory.stage = "paste"
        stage(gui, "paste")
        sent = qpc()
        key(gui, "ctrl+v")
        started = time.monotonic()
        snap = gui.wait("the caret on the pasted text's last line", lambda s: (caret(s) or (0, 0))[0] >= lines, 100)
        seen = qpc()
        frame = first_frame_after(gui, seen, 30)
        f = qpc_frequency()
        summary["paste_reported_s"] = round((seen - sent) / f, 3)
        summary["paste_visible_s"] = round(((frame or seen) - sent) / f, 3)
        print("paste visible after %.2f s" % summary["paste_visible_s"], flush=True)

        memory.stage = "type-after"
        stage(gui, "type-after")
        type_keys(gui, "x = 1; // after paste", 0.1)
        time.sleep(0.3)
        gap(gui, "type-after")

        memory.stage = "idle-after"
        stage(gui, "idle-after")
        time.sleep(5)
        gap(gui, "idle-after")

        memory.stage = "undo"
        stage(gui, "undo")
        t0 = time.monotonic()
        summary["undo_s"] = summary["redo_s"] = None
        for _ in range(12):  # the typed characters (one or more undo steps), then the paste: timed from its own Ctrl+Z
            t0 = time.monotonic()
            key(gui, "ctrl+z")
            try:
                gui.wait("undo", lambda s: (caret(s) or (99, 0))[0] < 5, 3)
                summary["undo_s"] = round(time.monotonic() - t0, 3)
                break
            except Failure:
                continue
        gap(gui, "undo")

        memory.stage = "redo"
        stage(gui, "redo")
        t0 = time.monotonic()
        for _ in range(4):
            key(gui, "ctrl+y")
            try:
                gui.wait("redo", lambda s: (caret(s) or (0, 0))[0] >= lines, 15)
                summary["redo_s"] = round(time.monotonic() - t0, 3)
                break
            except Failure:
                continue
        gap(gui, "redo")
        gui.results.append({"check": "undo and redo of the paste", "ok": summary["undo_s"] is not None and summary["redo_s"] is not None})

        memory.stage = "save"
        stage(gui, "save")
        path = os.path.join(os.path.dirname(gui.out), "fixture", "alpha", FILE)
        t0 = time.monotonic()
        key(gui, "ctrl+s")
        expect = len(text.replace("\r\n", "\n"))
        ok = False
        while time.monotonic() - t0 < 30:
            if os.path.exists(path) and os.path.getsize(path) >= expect - 2:
                ok = True
                break
            time.sleep(0.05)
        summary["save_s"] = round(time.monotonic() - t0, 3) if ok else None
        gui.results.append({"check": "save writes the pasted text", "ok": ok,
                            "note": "%s bytes on disk, %d expected" % (os.path.getsize(path) if os.path.exists(path) else None, expect)})
        gap(gui, "save")
        end(gui)

        after = latencies(gui, "type-after")
        summary["type_before_ms"] = latencies(gui, "type-before")
        summary["type_after_ms"] = after
        summary["first_key_after_ms"] = after[0] if after else None
        for name in ("type-before", "paste", "type-after", "idle-after", "undo", "redo", "save"):
            summary["interval_max_ms_" + name] = max_interval(gui, name)
        summary["memory_peak_mb"] = {k: round(v / 1048576.0, 1) for k, v in memory.peaks.items()}
        summary["memory_last_mb"] = {k: round(v / 1048576.0, 1) for k, v in memory.last.items()}
        gui.results.append({"check": "paste summary", "ok": True, "summary": summary})
        gui._save()
        with open(os.path.join(gui.out, "paste_summary.json"), "w") as fh:
            json.dump(summary, fh, indent=1)
        print(json.dumps(summary), flush=True)
    finally:
        memory.stop = True
        try:
            if saved is not None:
                set_clipboard(saved)
        except Failure:
            pass
    close_window(gui)


if __name__ == "__main__":
    run_port(run)
