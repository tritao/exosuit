#!/usr/bin/env python3
"""Exosuit's memory over time under a developer's workload (Windows): LSP navigation plus agent sessions in terminals.

    python scripts/memory-workload.py [--minutes 30] [--sample 5] [--agents 4] [--out DIR] [--no-agents]

One run starts an exohost of its own and a window on this repository with isolated state, like
scripts/memory-scenario.py (whose helpers it uses), then:
  1. opens NAV_FILES (Haxe sources, so the Haxe language server starts) and waits for the language server;
  2. a navigation round: for each NAV_TARGETS entry opens the file at the symbol, runs Go to Definition and Find
     References, then a workspace search for each SEARCHES term;
  3. measures the idle window for --idle seconds (no agents yet): `idle_before_agents`;
  4. creates --agents terminals and starts an agent session in each (AGENT_COMMAND: the `claude` CLI, with every editing
     and shell tool disallowed, asked a question about Exosuit's memory and speed in this repository);
  5. until --minutes have passed since the window appeared: a navigation round every --nav-every seconds, a follow-up
     question to every agent at half time, and a sample of every process every --sample seconds;
  6. stops driving, measures the idle window for --idle seconds again (`idle_end`), takes the window's region breakdown
     after a full collection and every other process's regions, and quits everything it started. --census records the
     window's allocation sites over that last idle interval to census-idle-end.json.

Every sample (samples.jsonl) has each process's role, working set and private bytes, and the window's and the workspace
service's GC heap and allocated bytes. Roles: window, workspace service, exohost, terminal host, LSP (the `haxeon lsp`
CLI and its LspMain-*.hl server, behind cmd.exe), other helpers, and the programs the terminals run (shells, agents)
which the totals leave out, like haxeon compiler workers. result.json holds the summary: per role the median and last
values, the private-bytes slope over the run's second half (MB/min; unbounded growth shows as a slope that does not
fall), the totals, idle GC allocation rates and the end snapshot's regions.
"""
from __future__ import annotations

import argparse
import ctypes
from ctypes import wintypes
import importlib.util
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time

_spec = importlib.util.spec_from_file_location("memory_scenario", Path(__file__).with_name("memory-scenario.py"))
MS = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(MS)

ROOT = MS.ROOT
NAV_FILES = [
    "src/workspace/client/RpcTerminalBackend.hx", "graphical/src/ui/TerminalPane.hx", "graphical/src/ui/ExosuitApp.hx",
    "agent/src/app/AgentMain.hx", "agent/src/workspace/runtime/WorkspaceTerminalManager.hx",
    "src/workspace/service/WorkspaceService.hx", "src/controller/LanguageController.hx", "src/editor/TextBuffer.hx",
    "src/workspace/Project.hx", "src/session/SessionPersistence.hx", "graphical/src/ui/WorkbenchPanel.hx",
    "graphical/src/ui/ScmPanelController.hx", "src/core/Application.hx", "graphical/src/ui/control/EditorControl.hx",
    "src/devtools/MemoryStats.hx", "graphical/src/ui/ExosuitDiagnostics.hx",
]
# (file, symbol): the file opens at the symbol's first occurrence for Go to Definition and Find References.
NAV_TARGETS = [
    ("graphical/src/ui/TerminalPane.hx", "refreshRows"), ("src/controller/LanguageController.hx", "activeDocument"),
    ("src/workspace/Project.hx", "pollChanges"), ("graphical/src/ui/ExosuitApp.hx", "requestFrame"),
    ("src/session/SessionPersistence.hx", "capture"), ("graphical/src/ui/WorkbenchPanel.hx", "syncState"),
    ("src/editor/TextBuffer.hx", "document"), ("src/controller/LanguageController.hx", "new LanguageServiceClient"), ("src/workspace/client/RpcTerminalBackend.hx", "hasControlGrant"),
]
SEARCHES = ["TextOffsetMap", "requestFrame", "MemoryStats"]
QUESTIONS = [
    "Read graphical/src/ui/TerminalPane.hx and native-packages/terminal/haxe/terminalkit/Emulator.hx. Where does Exosuit "
    "allocate memory on every repaint of a terminal, and how could it allocate less? Cite file:line. Do not edit anything.",
    "Why might the Exosuit window allocate memory while nobody touches it? Look at src/session/SessionPersistence.hx, "
    "graphical/src/ui/WorkbenchPanel.hx and graphical/src/ui/ScmPanelController.hx. Cite file:line. Do not edit anything.",
    "How does Exosuit start and talk to the Haxe language server (src/controller/LanguageController.hx and what it "
    "uses), and what would make it use less memory? Cite file:line. Do not edit anything.",
    "What in src/workspace/Project.hx rescans the project while idle, how often, and what does each rescan allocate? "
    "Cite file:line. Do not edit anything.",
]
FOLLOW_UP = "Now list the three changes you would make first, each with file:line and the memory it would save."
AGENT_COMMAND = ("claude --model sonnet --disallowedTools 'Edit,Write,NotebookEdit,MultiEdit,Bash,PowerShell,WebFetch,"
                 "WebSearch' -- '{question}'")
# The totals count Exosuit's own processes only.
EXCLUDED_ROLES = {"terminal program", "compiler worker", "ctl client"}


def progress(text: str) -> None:
    print(f"{time.strftime('%H:%M:%S')} {text}", file=sys.stderr, flush=True)


class GuiLock:
    """The machine-wide lock GUI captures take (measure.ps1), held only while the window appears and is parked, so a
    window appearing never lands in another track's capture. Held by the thread that took it."""

    def __init__(self, minutes: float = 7) -> None:
        self.minutes = minutes
        kernel32 = ctypes.windll.kernel32
        kernel32.CreateMutexW.restype = wintypes.HANDLE
        kernel32.CreateMutexW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR]
        kernel32.ReleaseMutex.argtypes = [wintypes.HANDLE]
        self.handle = kernel32.CreateMutexW(None, False, "Global\\exosuit-perf-gui")

    def __enter__(self):
        if self.minutes <= 0:
            return self
        progress("waiting for the GUI lock")
        ctypes.windll.kernel32.WaitForSingleObject(self.handle, int(self.minutes * 60 * 1000))
        return self

    def __exit__(self, *_):
        if self.minutes > 0:
            ctypes.windll.kernel32.ReleaseMutex(self.handle)


def environment(run: Path, state: Path) -> dict[str, str]:
    env = MS.environment(run, state)
    # The agents in the terminals are top-level `claude` sessions, not children of whatever session runs this script.
    for name in list(env):
        if name.startswith("CLAUDE"):
            del env[name]
    return env


def role_of(entry: dict) -> str:
    role, command = entry["role"], entry.get("command", "").lower()
    if " --ctl" in command:  # this script's own control-plane calls (exohost.py --ctl), not Exosuit's processes
        return "ctl client"
    if "lspmain" in command or (" lsp" in command and "haxeon" in command):
        return "lsp"
    if role in ("window", "workspace service", "exohost", "terminal host", "terminal program", "compiler worker"):
        if role == "workspace service" and "--spare" in command:
            return "workspace service spare"
        return role
    return "helper " + role


def sample(env: dict, state: Path, launcher: int, window: int, run: Path, started: float) -> dict:
    out: dict = {"t": round(time.time() - started, 1), "processes": []}
    for entry in MS.checkout_processes(state, launcher):
        entry["role"] = role_of(entry)
        out["processes"].append({k: entry.get(k) for k in ("role", "pid", "rss_mb", "private_mb", "command")})
    try:
        stats = MS.call(env, "exosuit.memory", timeout=20)
        out["window_gc"] = {"heap_mb": round(stats["heapBytes"] / 2**20, 1), "allocated_mb": round(stats["allocatedBytes"] / 2**20, 1),
                            "at": stats["at"]}
    except Exception as error:  # noqa: BLE001 - a busy window: record and go on
        out["window_gc_error"] = str(error)[:200]
    for path in (run / "memory-stats").glob("service-*.json"):
        try:
            stats = json.loads(path.read_text())
            out.setdefault("service_gc", {})[path.stem] = {"heap_mb": round(stats["heapBytes"] / 2**20, 1),
                                                           "allocated_mb": round(stats["allocatedBytes"] / 2**20, 1), "at": stats["at"]}
        except (OSError, ValueError, KeyError):
            pass
    totals: dict = {}
    for entry in out["processes"]:
        if entry["role"] in EXCLUDED_ROLES or entry.get("private_mb") is None:
            continue
        slot = totals.setdefault(entry["role"], {"count": 0, "rss_mb": 0.0, "private_mb": 0.0})
        slot["count"] += 1
        slot["rss_mb"] = round(slot["rss_mb"] + entry["rss_mb"], 1)
        slot["private_mb"] = round(slot["private_mb"] + entry["private_mb"], 1)
    out["roles"] = totals
    out["total_rss_mb"] = round(sum(v["rss_mb"] for v in totals.values()), 1)
    out["total_private_mb"] = round(sum(v["private_mb"] for v in totals.values()), 1)
    return out


def slope(points: list[tuple[float, float]]) -> float | None:
    """Least-squares slope in MB per minute."""
    if len(points) < 3:
        return None
    xs, ys = [p[0] / 60 for p in points], [p[1] for p in points]
    mx, my = statistics.fmean(xs), statistics.fmean(ys)
    den = sum((x - mx) ** 2 for x in xs)
    return round(sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / den, 3) if den else None


def idle_rate(env: dict, seconds: float, census: Path | None = None) -> dict:
    """The window's GC allocation rate over `seconds` nobody drives it; `census` records its allocation sites there
    (read it with `haxeon heap allocations FILE`)."""
    before = MS.call(env, "exosuit.memory", {"census": "start"} if census else None)
    time.sleep(seconds)
    after = MS.call(env, "exosuit.memory", {"census": "dump", "path": str(census)} if census else None, timeout=120)
    return {"seconds": round(after["at"] - before["at"], 1),
            "alloc_mb_s": round(((after["allocatedBytes"] - before["allocatedBytes"]) % 2**32) / 2**20 / (after["at"] - before["at"]), 3),
            "collections": after["collections"] - before["collections"]}


def first_position(path: Path, symbol: str) -> tuple[int, int]:
    for number, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        column = line.find(symbol)
        if column >= 0:
            return number, column + len(symbol)  # 1-based: on the symbol's last character
    return 1, 1


def active_titles(env: dict) -> list[str]:
    """Each pane's active tab (a document's path), to see where Go to Definition went."""
    panes = state_of(env).get("panes") or []
    titles = []
    for pane in panes:
        tabs, index = pane.get("tabs") or [], pane.get("active", -1)
        if 0 <= index < len(tabs):
            titles.append(str(tabs[index].get("title", ""))[-60:])
    return titles


def state_of(env: dict) -> dict:
    return MS.call(env, "exosuit.state.get", timeout=20).get("state") or {}


def navigation_round(env: dict, log: list) -> None:
    """Go to Definition and Find References at each target, then workspace searches; records what each step did."""
    for name, symbol in NAV_TARGETS:
        line, column = first_position(ROOT / name, symbol)
        step: dict = {"file": name, "symbol": symbol, "line": line}
        try:
            MS.call(env, "editor.open", {"path": str(ROOT / name), "line": line, "column": column}, timeout=30)
            time.sleep(1.0)
            step["definition"] = MS.call(env, "exosuit.command.run", {"name": "exosuit.language:go-to-definition"}, timeout=30)
            time.sleep(2.0)
            step["active_after_definition"] = active_titles(env)
            MS.call(env, "editor.open", {"path": str(ROOT / name), "line": line, "column": column}, timeout=30)
            time.sleep(0.5)
            step["references"] = MS.call(env, "exosuit.command.run", {"name": "exosuit.language:find-references"}, timeout=30)
            time.sleep(2.0)
            MS.call(env, "exosuit.ui.key", {"chord": "Escape"}, timeout=20)
        except Exception as error:  # noqa: BLE001 - recorded; the round goes on
            step["error"] = str(error)[:300]
        log.append(step)
    for term in SEARCHES:
        step = {"search": term}
        try:
            step["open"] = MS.call(env, "exosuit.command.run", {"name": "exosuit.workspace:search"}, timeout=30)
            time.sleep(0.5)
            MS.call(env, "exosuit.ui.key", {"chord": "Ctrl+A"}, timeout=20)
            MS.call(env, "exosuit.ui.type", {"text": term}, timeout=20)
            MS.call(env, "exosuit.ui.key", {"chord": "Enter"}, timeout=20)
            time.sleep(3.0)
            MS.call(env, "exosuit.ui.key", {"chord": "Escape"}, timeout=20)
        except Exception as error:  # noqa: BLE001
            step["error"] = str(error)[:300]
        log.append(step)


def search_bench(env: dict, repeats: int, census_dir: Path | None = None) -> list[dict]:
    """The window's allocated MB over a workspace search of each SEARCHES term, `repeats` times, beside the same time
    idle; settles 20 s first so the project scan is done."""
    def allocated() -> float:
        return MS.call(env, "exosuit.memory", timeout=20)["allocatedBytes"]
    time.sleep(20)
    rows = []
    for number in range(repeats):
        for term in SEARCHES:
            census = census_dir / f"census-search-{number}-{term}.json" if census_dir else None
            before = allocated()
            time.sleep(8.0)
            idle = (allocated() - before) % 2**32 / 2**20
            if census:
                MS.call(env, "exosuit.memory", {"census": "start"})
            before = allocated()
            MS.call(env, "exosuit.command.run", {"name": "exosuit.workspace:search"}, timeout=30)
            time.sleep(0.5)
            MS.call(env, "exosuit.ui.key", {"chord": "Ctrl+A"}, timeout=20)
            MS.call(env, "exosuit.ui.type", {"text": term}, timeout=20)
            MS.call(env, "exosuit.ui.key", {"chord": "Enter"}, timeout=20)
            started = time.time()
            # Done once the window allocates like an idle one again: under 1 MB in each of two seconds in a row.
            done = None
            # allocatedBytes is 32-bit: add it up between close readings so a long search cannot wrap it unseen.
            searched, last, quiet = 0.0, before, 0
            while time.time() - started < 240:
                time.sleep(1.0)
                now_allocated = allocated()
                step_mb = (now_allocated - last) % 2**32 / 2**20
                searched += step_mb
                last = now_allocated
                quiet = quiet + 1 if step_mb < 1.0 else 0
                if quiet >= 2 and time.time() - started > 3:
                    done = round(time.time() - started - 2, 1)
                    break
            searched += (allocated() - last) % 2**32 / 2**20
            if census:
                MS.call(env, "exosuit.memory", {"census": "dump", "path": str(census)}, timeout=120)
            MS.call(env, "exosuit.ui.key", {"chord": "Escape"}, timeout=20)
            rows.append({"term": term, "round": number, "search_mb": round(searched, 1), "seconds": done, "idle_mb_8s": round(idle, 1)})
            progress(f"search {term}: {searched:.1f} MB in {done} s (idle {idle:.1f} MB in 8 s)")
    return rows


def references_enabled(env: dict) -> bool:
    listed = MS.call(env, "exosuit.commands.list", {"available": True}, timeout=20).get("commands", [])
    return any(c.get("name") == "exosuit.language:find-references" for c in listed)


def lsp_up(state: Path, launcher: int) -> bool:
    return any(role_of(e) == "lsp" and "hl.exe" in (e.get("command") or "").lower()
               for e in MS.checkout_processes(state, launcher))


def start_agent(env: dict, terminal: str, question: str) -> str:
    MS.call(env, "exosuit.terminal.send", {"id": terminal, "text": AGENT_COMMAND.format(question=question.replace("'", "''")) + "\r"})
    # A folder claude has not seen asks whether to trust it, with "No, exit" selected: move down to "Yes" and confirm.
    status = "no prompt seen"
    for _ in range(30):
        time.sleep(1.5)
        rows = "\n".join(MS.call(env, "exosuit.terminal.read", {"id": terminal})["rows"]).lower()
        if "yes, i trust this folder" in rows and "enter to confirm" in rows:
            MS.call(env, "exosuit.terminal.send", {"id": terminal, "text": "\x1b[B"})
            time.sleep(0.5)
            MS.call(env, "exosuit.terminal.send", {"id": terminal, "text": "\r"})
            status = "trusted the folder"
            time.sleep(3)
            continue
        if "esc to interrupt" in rows or "read(" in rows or "search(" in rows:
            return status + ", working"
        if "didn't start" in rows:
            return status + ", claude did not start"
    return status


def summarize(samples: list[dict]) -> dict:
    roles = sorted({role for s in samples for role in s["roles"]})
    half = samples[len(samples) // 2:]
    out: dict = {"roles": {}}
    for role in roles:
        private = [s["roles"][role]["private_mb"] for s in samples if role in s["roles"]]
        rss = [s["roles"][role]["rss_mb"] for s in samples if role in s["roles"]]
        out["roles"][role] = {
            "count_last": next((s["roles"][role]["count"] for s in reversed(samples) if role in s["roles"]), 0),
            "private_median": round(statistics.median(private), 1), "private_last": private[-1], "private_max": max(private),
            "rss_median": round(statistics.median(rss), 1), "rss_last": rss[-1],
            "private_slope_mb_min_2nd_half": slope([(s["t"], s["roles"][role]["private_mb"]) for s in half if role in s["roles"]]),
        }
    for key in ("total_private_mb", "total_rss_mb"):
        values = [s[key] for s in samples]
        out[key] = {"median": round(statistics.median(values), 1), "last": values[-1], "max": max(values),
                    "slope_mb_min_2nd_half": slope([(s["t"], s[key]) for s in half])}
    gc = [(s["t"], s["window_gc"]) for s in samples if "window_gc" in s]
    if len(gc) >= 2:
        # allocatedBytes is a 32-bit counter in the window: it wraps every 4 GiB.
        total = sum((b["allocated_mb"] - a["allocated_mb"]) % 4096 for (_, a), (_, b) in zip(gc, gc[1:]))
        out["window_alloc_mb_s_run"] = round(total / (gc[-1][1]["at"] - gc[0][1]["at"]), 3)
        out["window_gc_heap_slope_mb_min_2nd_half"] = slope([(t, g["heap_mb"]) for t, g in gc[len(gc) // 2:]])
    return out


def run_workload(options, out: Path, sockets: Path) -> dict:
    run = out
    state = sockets / "w"
    shutil.rmtree(state, ignore_errors=True)
    state.mkdir(mode=0o700, parents=True)
    env = environment(run, state)
    result: dict = {"options": {k: str(v) for k, v in vars(options).items()}, "phases": {}, "navigation": []}
    samples_file = open(run / "samples.jsonl", "w")
    samples: list[dict] = []
    log = open(run / "window.log", "w")
    stop_sampling = threading.Event()
    with GuiLock(options.gui_lock_minutes):
        launcher = subprocess.Popen([sys.executable, str(ROOT / "scripts" / "run.py"), str(ROOT)], env=env, cwd=ROOT,
                                    stdout=log, stderr=subprocess.STDOUT, creationflags=subprocess.CREATE_NEW_PROCESS_GROUP)
        started = time.time()
        try:
            window = MS.wait("the window process", lambda: next((pid for pid, command in MS.children(launcher.pid)
                                                                 if MS.mentions(command, MS.WINDOW)), None), 300, 0.1)
            result["window_parked"] = bool(MS.wait("the window to park", lambda: MS.park_window(window), 60, 0.05))
        except Exception:
            MS.kill_tree(launcher.pid)
            raise
    try:
        MS.wait("the window", lambda: f"pid {window} " in MS.ctl(env, "list", timeout=10), 180, 1.0)
        result["phases"]["window"] = round(time.time() - started, 1)
        appeared = time.time()

        def sampler() -> None:
            while not stop_sampling.is_set():
                try:
                    s = sample(env, state, launcher.pid, window, run, appeared)
                    s["phase"] = result.get("phase")
                    samples.append(s)
                    samples_file.write(json.dumps(s) + "\n")
                    samples_file.flush()
                except Exception as error:  # noqa: BLE001
                    progress(f"sample failed: {error}")
                stop_sampling.wait(options.sample)
        threading.Thread(target=sampler, daemon=True).start()
        result["phase"] = "files"
        for name in NAV_FILES:  # editor.open, not `exosuitctl open`, which also focuses (activates) the window
            MS.call(env, "editor.open", {"path": str(ROOT / name)}, timeout=30)
        result["phases"]["files"] = round(time.time() - appeared, 1)
        if options.search_bench:
            result["search_bench"] = search_bench(env, options.search_bench, run if options.census else None)
            return result
        try:
            MS.wait("the language server", lambda: lsp_up(state, launcher.pid), 120, 2.0)
            result["lsp_started"] = True
        except TimeoutError:
            result["lsp_started"] = False
        # Ready: Find References is enabled for the active Haxe file once the server answered `initialize`.
        ready_from = time.time()
        try:
            MS.wait("the language server to be ready", lambda: references_enabled(env), 300, 2.0)
            result["lsp_ready_seconds"] = round(time.time() - ready_from, 1)
        except TimeoutError:
            result["lsp_ready_seconds"] = None
        result["phase"] = "navigation"
        nav = []
        navigation_round(env, nav)
        result["navigation"].append({"t": round(time.time() - appeared, 1), "steps": nav})
        result["phases"]["first_navigation"] = round(time.time() - appeared, 1)
        result["phase"] = "idle-before-agents"
        time.sleep(options.settle)
        result["idle_before_agents"] = idle_rate(env, options.idle)
        result["phase"] = "agents"
        terminals = []
        for number in range(options.agents):
            created = MS.call(env, "exosuit.terminal.create")
            terminal = created.get("id") or created.get("result", {}).get("id")
            terminals.append(terminal)
            MS.wait("the terminal's prompt", lambda: any(row.strip() for row in MS.call(env, "exosuit.terminal.read", {"id": terminal})["rows"]), 60)
            if not options.no_agents:
                result.setdefault("agent_starts", []).append(start_agent(env, terminal, QUESTIONS[number % len(QUESTIONS)]))
        result["terminals"] = terminals
        result["phases"]["agents"] = round(time.time() - appeared, 1)
        end = appeared + options.minutes * 60
        next_nav = time.time() + options.nav_every
        followed = False
        result["phase"] = "work"
        while time.time() < end:
            if not followed and not options.no_agents and time.time() > appeared + options.minutes * 30:
                for terminal in terminals:
                    MS.call(env, "exosuit.terminal.send", {"id": terminal, "text": FOLLOW_UP + "\r"})
                followed = True
                if options.census and not options.no_agents:
                    # While the agents answer the follow-up: what the window allocates for live terminals.
                    result["work_rate"] = idle_rate(env, 20, run / "census-work.json")
            if time.time() >= next_nav and time.time() < end - 90:  # the last idle interval starts quiet
                nav = []
                navigation_round(env, nav)
                result["navigation"].append({"t": round(time.time() - appeared, 1), "steps": nav})
                next_nav = time.time() + options.nav_every
            time.sleep(1.0)
        result["phase"] = "idle-end"
        result["agent_screens"] = {}
        for terminal in terminals:
            try:
                rows = MS.call(env, "exosuit.terminal.read", {"id": terminal})["rows"]
                result["agent_screens"][terminal] = [row for row in rows if row.strip()][-12:]
            except Exception as error:  # noqa: BLE001
                result["agent_screens"][terminal] = str(error)[:200]
        try:  # what the window reported (a language server that failed shows here)
            result["window_errors"] = (state_of(env).get("errors") or [])[-20:]
        except Exception as error:  # noqa: BLE001
            result["window_errors"] = str(error)[:200]
        result["idle_end"] = idle_rate(env, options.idle, run / "census-idle-end.json" if options.census else None)
        stop_sampling.set()
        time.sleep(1)
        result["summary"] = summarize(samples)
        if not options.no_regions:
            stats = MS.call(env, "exosuit.memory", {"collect": True})
            shot = MS.measure_process(window)
            shot["gc_heap_mb"] = round(stats["heapBytes"] / 2**20, 1)
            found = MS.REGIONS.breakdown(window, gpu=True, heap_walk=True)
            shot["groups"] = MS.REGIONS.groups(found)
            shot["totals"] = found["totals"]
            result["window_end"] = shot
            others = []
            for entry in MS.checkout_processes(state, launcher.pid):
                entry["role"] = role_of(entry)
                if entry["pid"] == window or entry["role"] in EXCLUDED_ROLES:
                    continue
                try:
                    found = MS.REGIONS.breakdown(entry["pid"])
                    entry["groups"] = MS.REGIONS.groups(found)
                except OSError:
                    pass
                others.append(entry)
            result["processes_end"] = others
    finally:
        stop_sampling.set()
        result.pop("phase", None)
        (run / "result.json").write_text(json.dumps(result, indent=2))
        try:
            subprocess.run([sys.executable, str(ROOT / "scripts" / "exohost.py"), "quit"], env=env, capture_output=True, timeout=60)
        except subprocess.TimeoutExpired:
            pass
        try:
            launcher.wait(30)
        except subprocess.TimeoutExpired:
            MS.kill_tree(launcher.pid)
        log.close()
        samples_file.close()
        time.sleep(2)
        left = MS.checkout_processes(state, launcher.pid if launcher.poll() is None else None)
        if left:
            result["left_running"] = [{k: e.get(k) for k in ("role", "pid", "command")} for e in left]
            for entry in left:
                MS.kill_tree(entry["pid"])
        (run / "result.json").write_text(json.dumps(result, indent=2))
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--minutes", type=float, default=30)
    parser.add_argument("--sample", type=float, default=5)
    parser.add_argument("--agents", type=int, default=4)
    parser.add_argument("--no-agents", action="store_true", help="plain terminals, no agent sessions")
    parser.add_argument("--nav-every", type=float, default=180, help="seconds between navigation rounds")
    parser.add_argument("--settle", type=float, default=45, help="seconds after the first navigation round (searches finish)")
    parser.add_argument("--idle", type=float, default=30)
    parser.add_argument("--no-regions", action="store_true")
    parser.add_argument("--census", action="store_true", help="the window's allocation sites over the last idle interval")
    parser.add_argument("--gui-lock-minutes", type=float, default=7,
                        help="how long to wait for the GUI lock before the window appears anyway; 0: do not take it")
    parser.add_argument("--search-bench", type=int, default=0,
                        help="instead of the workload: the window's allocation over N rounds of workspace searches")
    parser.add_argument("--out", type=Path)
    options = parser.parse_args()
    if not MS.WINDOWS:
        print("Windows only", file=sys.stderr)
        return 2
    for built in (MS.WINDOW, MS.AGENT, MS.EXOHOST):
        if not built.is_file():
            print(f"{built} is not built; run scripts/build-windows.ps1", file=sys.stderr)
            return 127
    out = (options.out or ROOT / "build" / "memory-workload" / time.strftime("%Y%m%d-%H%M%S")).resolve()
    out.mkdir(parents=True, exist_ok=True)
    named = os.environ.get("EXOSUIT_AGENT_STATE_HOME")
    sockets = Path(named) if named else Path(tempfile.mkdtemp(prefix="exw"))
    result = run_workload(options, out, sockets)
    print(json.dumps({k: result.get(k) for k in ("summary", "idle_before_agents", "idle_end", "lsp_started")}, indent=2))
    print(f"results: {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
