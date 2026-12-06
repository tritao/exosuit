"""A terminal host keeps reading its program's output at full speed while no editor or workspace service is attached.

An editor (A) opens the workspace Alpha, makes a terminal and types a command that waits a few seconds, then writes
MEGABYTES MiB of output and records how long the writes took. A is closed and the workspace service stopped while it
waits, so the host is detached when the output starts. A host that reads only when an event comes would leave each read
budget's remainder unread for its whole idle wait and throttle the program (review of 12-06, about 1 MiB/s); the check
asks for at least 3 MiB/s (main: 4.1). Everything started here is stopped at the end. Built on term_survive.py."""
import glob
import json
import os
import subprocess
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from m19_common import *  # noqa: F401,F403
from gui_driver import Gui
from m19_folders import open_by_double_click
from m19_sessions_drag import new_terminal
from m19_two_windows_restart import close_window, command_line
from sweep_common import running_services, stop_services

FIXTURE = {"workspaces": ["alpha"], "open": None, "appArgs": ["--open-workbench"]}
MEGABYTES = 20


def run(gui):
    out_dir = os.path.dirname(gui.out)
    state_dir = os.path.join(out_dir, "agent-state")
    result_file = os.path.join(out_dir, "detached-output.txt")
    started = []

    def hosts():
        found = []
        for path in glob.glob(os.path.join(state_dir, "workspaces", "*", "terminal-hosts", "*", "host.json")):
            try:
                found.append(json.load(open(path))["pid"])
            except (OSError, ValueError, KeyError):
                pass
        return found

    def editor(name, arguments):
        program = next(x for x in arguments if x.lower().endswith(".hl"))
        root = os.path.abspath(os.path.join(os.path.dirname(program), "..", "..", ".."))
        env = dict(os.environ)
        native = os.path.join(os.path.dirname(program), "native")
        libraries = [os.path.join(native, d) for d in sorted(os.listdir(native))] if os.path.isdir(native) else []
        libraries.append(os.path.dirname(arguments[0]))
        env["PATH"] = os.pathsep.join(libraries + [env.get("PATH", "")])
        os.makedirs(gui.out, exist_ok=True)
        log = open(os.path.join(gui.out, name + ".log"), "w")
        process = subprocess.Popen(arguments, env=env, cwd=root, stdout=log, stderr=subprocess.STDOUT, creationflags=0x08000000)
        started.append(process.pid)
        return Gui(process.pid, os.path.join(gui.out, "window-" + name), max(10, gui.deadline - time.monotonic()), 30)

    host_pids = []
    try:
        gui.wait("workspace rows", lambda s: len(s["state"]["machineWorkspaces"]) == 1 and gui.find(s, pattern="^w:"), 60)
        alpha = ws(gui.state(), "Alpha")["id"]
        launch = [x for x in command_line(gui.pid) if not x.startswith("--context=")]
        a = editor("a", launch)
        a.wait("workspace rows in A", lambda s: len(s["state"]["machineWorkspaces"]) == 1 and a.find(s, pattern="^w:"), 40)
        open_by_double_click(a, alpha, "Alpha")
        show_workbench(a)
        gui.step("a terminal whose command writes %d MiB once the editor and the service are gone" % MEGABYTES)
        new_terminal(a, "w:" + alpha)
        a.check("the terminal has a tab", lambda s: any(t["kind"] == "terminal" for p in s["state"]["panes"] for t in p["tabs"]), 10)
        time.sleep(2.5)
        command = ("sleep 8;$b=('x'*1023+[char]10)*1024;$w=[Diagnostics.Stopwatch]::StartNew();"
                   "for($i=0;$i -lt %d;$i++){[Console]::Out.Write($b)};[Console]::Out.Flush();"
                   "\"$($w.Elapsed.TotalSeconds)\">%s") % (MEGABYTES, result_file)
        a.type_text(command, delay=0.01)
        a.chord("enter")
        host_pids.extend(hosts())
        closed = close_window(a, a.pid)
        gui.results.append({"check": "editor A closed", "ok": closed, "note": ""})
        stop_services(out_dir, state_dir)
        end = time.monotonic() + 15
        while running_services(state_dir) and time.monotonic() < end:
            time.sleep(0.2)
        gui.results.append({"check": "the workspace service stopped", "ok": not running_services(state_dir), "note": ""})
        end = time.monotonic() + 70
        seconds = None
        while time.monotonic() < end and seconds is None:
            try:
                with open(result_file, encoding="utf-8-sig", errors="replace") as f:
                    seconds = float(f.read().strip().replace(",", "."))
            except (OSError, ValueError):
                time.sleep(0.5)
        rate = MEGABYTES / seconds if seconds else 0.0
        gui.results.append({"check": "a detached host reads %d MiB at 3 MiB/s or more" % MEGABYTES, "ok": rate >= 3.0,
                            "seconds": seconds, "note": "%s s, %.1f MiB/s" % (seconds, rate)})
    finally:
        for window in (locals().get("a"),):
            if window is not None:
                gui.results.extend(window.results)
        for pid in started:
            subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"], capture_output=True)
        stop_services(out_dir, state_dir)
        for pid in set(host_pids + hosts()):
            subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"], capture_output=True)


if __name__ == "__main__":
    main(run)
