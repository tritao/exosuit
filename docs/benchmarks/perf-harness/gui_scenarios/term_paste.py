"""A 1 MiB paste (PASTE_MIB for more) into a terminal whose program reads it: how long until the program has all of it.

A new terminal starts `python paste_reader.py`, which reads 1024 lines from standard input and writes, to a file, the
seconds from its start to the last line. The scenario sends 1024 lines of 1023 characters (exosuit.terminal.send in 64 KiB
parts, what a paste does) and reports the time from the send to the file. Review of 12-06: a terminal host that waited for an event
after a partial read took about 4.5 s; main about 0.2 s. Checks that it takes under 3 s.

    measure.ps1 -Name <run> -Drive term_paste"""
import hashlib
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403
from sweep_common import terminal_ids, fresh_terminal, terminal_shown

MIB = int(os.environ.get("PASTE_MIB", os.environ.get("TERM_PASTE_MIB", "1")))  # PASTE_MIB (or TERM_PASTE_MIB): the paste's size in MiB (default 1; budget 3 s per MiB)
LINES = 1024 * MIB
READER = r'''
import hashlib, sys, time
start = time.monotonic()
n = 0
digest = hashlib.sha256()
for line in sys.stdin:
    n += 1
    digest.update(line.rstrip("\r\n").encode() + b"\n")
    if n >= %d:
        break
open(sys.argv[1], "w").write("%%.3f %%d %%s" %% (time.monotonic() - start, n, digest.hexdigest()))
''' % LINES

FIXTURE = port_fixture({"workspaces": ["alpha"], "open": "alpha"})


def run(gui):
    out_dir = os.path.dirname(gui.out)
    reader = os.path.join(out_dir, "paste_reader.py")
    done = os.path.join(out_dir, "paste_done.txt")
    with open(reader, "w") as f:
        f.write(READER)
    show_workbench(gui)
    before = terminal_ids(gui.state())
    gui.click(gui.element("New terminal", role="1"))
    terminal = fresh_terminal(gui, before, "New terminal adds a terminal to the catalog")
    gui.check("the shell prints its prompt", lambda s: "PS " in terminal_shown(s["state"]), 30)
    gui.call("exosuit.terminal.send", {"id": terminal, "text": 'python "%s" "%s"\r' % (reader, done)})
    time.sleep(3.0)  # python starts
    payload = "".join(("%04d" % i) + "x" * 1019 + "\r" for i in range(LINES))
    started = time.monotonic()
    # PASTE_PART_KIB per call (default 64): a paste in the window is one sendText of all of it; parts measure the control
    # plane's per-call cost as well.
    part = int(os.environ.get("PASTE_PART_KIB", "64")) * 1024
    for at in range(0, len(payload), part):
        gui.call("exosuit.terminal.send", {"id": terminal, "text": payload[at:at + part]}, timeout=60 * MIB)
    sent = time.monotonic() - started
    seconds = None
    end = time.monotonic() + 20 + 6 * MIB
    while time.monotonic() < end:
        if os.path.exists(done):
            seconds = time.monotonic() - started
            break
        time.sleep(0.02)
    note = open(done).read() if os.path.exists(done) else "no result"
    # The program's checksum of the lines it read against the paste's: every byte arrived, in order.
    expected = hashlib.sha256("".join(("%04d" % i) + "x" * 1019 + "\n" for i in range(LINES)).encode()).hexdigest()
    gui.results.append({"check": "the program read the paste byte for byte", "ok": note.endswith(expected), "note": note[-70:]})
    gui.results.append({"check": "%d MiB paste reaches the program in under %d s" % (MIB, 3 * MIB), "ok": seconds is not None and seconds < 3.0 * MIB,
                        "seconds": seconds, "note": "send call %.2f s, all read after %s s (reader: %s)" % (sent, seconds, note)})


if __name__ == "__main__":
    run_port(run)
