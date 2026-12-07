"""Editor typing through the real keyboard path: SendInput key presses (virtual-key codes, as a keyboard sends them), so
each character goes through Windows' input queue, the window's message loop and WM_CHAR, not exohost's control pipe.
Same fixture as render_cost (a 6000-line source file, caret in the editor).

  type-real   62 characters (lowercase and spaces), 0.1 s apart: input (the SendInput stamp) -> the app's next rendered frame

Needs an unlocked desktop (SendInput does not reach a locked session); holds measure.ps1's screen lock.

    measure.ps1 -Name <run> -Drive type_real      then: python render_cost_report.py runs/<run>"""
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403
from gui_driver import qpc, user32  # noqa: E402
import gui_driver  # noqa: E402
import render_cost
from render_cost import stage, gap

prepare = render_cost.prepare
FIXTURE = render_cost.FIXTURE
TEXT = "var rendercost frames glyphs typing through the real keyboard "


def send_key(gui, vk):
    """One key press and release, stamped as an input mark just before the press goes out."""
    if gui._foreground_pid() != gui.pid:
        raise Failure("the foreground window is not the editor's; refusing to send keys")
    mark(gui, "type " + chr(vk).lower())
    for flags in (0, 0x2):
        i = gui.driver.INPUT(type=gui.driver.INPUT_KEYBOARD)
        i.u.ki = gui.driver.KEYBDINPUT(vk, user32.MapVirtualKeyW(vk, 0), flags, 0, 0)
        gui.sent.append(("keydown" if flags == 0 else "keyup", qpc(), vk))
        gui.driver.send(i)
        time.sleep(0.02)


def run(gui):
    attached(gui, "Alpha")
    open_file(gui, "Big.hx")
    gui.wait("Big.hx in a tab", lambda s: "Big.hx" in tabs(s["state"]), 20)
    check_traced(gui)
    v = gui.snapshot()["viewport"]
    gui.call("exosuit.ui.activate", {"x": v["width"] * 0.55, "y": v["height"] * 0.45, "button": "left", "count": 1})
    gui.focus()
    time.sleep(1.5)
    stage(gui, "type-real")
    for ch in TEXT:
        send_key(gui, 0x20 if ch == " " else ord(ch.upper()))
        time.sleep(0.08)
    gap(gui, "type-real")
    end(gui)
    close_window(gui)


if __name__ == "__main__":
    def wrapped(gui):
        from port_common import _marks
        _marks(gui)
        try:
            run(gui)
        finally:
            if not any(kind == "end" for kind, _, _ in gui.marks):
                end(gui)
    gui_driver.main(wrapped, real_input=True)
