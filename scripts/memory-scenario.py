#!/usr/bin/env python3
"""A repeatable memory measurement of the desktop editor and its workspace service (macOS; Linux reads /proc; Windows psutil).

    python3 scripts/memory-scenario.py [--runs 3] [--out DIR] [--settle 20] [--census]

Each run starts an exohost of its own (a fresh home and state, never the user's) and a window on this repository, then:
  1. opens FILES (10 source files) in tabs;
  2. creates 3 terminals and runs an output-heavy command in each (COMMANDS), waiting for each one's end marker;
  3. lets things settle (--settle seconds), measures, and quits everything it started (`exohost quit`).

What is measured, for the window and the workspace service:
  rss_mb         `ps -o rss`
  footprint_mb   phys_footprint, and footprint_peak_mb its peak (`vmmap --summary`); graphics_mb and malloc_mb are the
                 footprint's graphics and malloc categories (`footprint`)
  gc_heap_mb     the HashLink GC's heap pages (window: after a full collection, `exosuitctl call exosuit.memory
                 {"collect":true}`; service: the EXOSUIT_MEMORY_STATS file it writes)
  alloc_mb_s     GC bytes allocated per second while idle after settling (the churn of a window nobody touches), over
                 --idle seconds; the window's alloc_mb is what the whole scenario allocated
On Windows (psutil) rss_mb is the working set, private_mb the private bytes (commit), footprint_peak_mb the peak working
set and private_peak_mb the peak private bytes; the terminals run PowerShell versions of COMMANDS, and the window is
moved off-screen (without activating it) as soon as it appears. `processes` in each result lists every process running
from this checkout's builds (exohost, services, compiler workers, the window) with the same numbers.
The summary is the median of the runs. Everything goes to DIR (default build/memory-scenario/<time>): summary.json,
run-N/result.json (with the window at each step), and each run's logs. --census records the window's allocation census
over the idle interval to run-N/census-idle.json (read it with `haxeon heap allocations FILE`); --census-scenario records
it from the window's start until the terminals finished to run-N/census-scenario.json. --regions (Windows) records
scripts/memory-regions.py breakdowns of the window, after a full collection, with 0 files open, after the counts
--regions-at names (1,5,10) and at the end, under `snapshots` in run-N/result.json; `startup` traces the window's
regions from its start to the first snapshot, and every other Exosuit process gets its regions in `processes`. With
--census-scenario, a window that exits during the dump has its exit code recorded as `window_exit_code`. Sockets, and exohost's
home that holds its socket, live under EXOSUIT_AGENT_STATE_HOME (keep it short: a Unix socket path must fit 104 bytes),
else under a temporary folder in /tmp (the system's temporary folder on Windows).
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

import haxeon_paths

ROOT = Path(__file__).resolve().parent.parent
HAXEON = Path(os.environ.get("HAXEON_ROOT", ROOT / "haxeon"))
WINDOW = ROOT / "graphical" / "build" / "host" / "main.hl"
AGENT = ROOT / "agent" / "build" / "host" / "main.hl"
EXOHOST = ROOT / "exohost" / "build" / "host" / "main.hl"

FILES = [
    "src/workspace/client/RpcTerminalBackend.hx", "graphical/src/ui/TerminalPane.hx", "graphical/src/ui/ExosuitApp.hx",
    "agent/src/app/AgentMain.hx", "agent/src/workspace/runtime/WorkspaceTerminalManager.hx",
    "src/workspace/service/WorkspaceService.hx", "native-packages/terminal/src/terminalkit.c", "scripts/run.py",
    "README.md", "docs/ARCHITECTURE.md",
]
COMMANDS = ["seq 1 200000", "find haxeon -name '*.hx'", "ls -laR haxeon/stdlib haxeon/packages"]
WINDOWS = os.name == "nt"
if WINDOWS:  # the terminals run PowerShell
    import ctypes
    from ctypes import wintypes
    import psutil
    ctypes.windll.kernel32.OpenProcess.restype = wintypes.HANDLE
    ctypes.windll.kernel32.WaitForSingleObject.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    ctypes.windll.kernel32.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
    import importlib.util
    _spec = importlib.util.spec_from_file_location("memory_regions", Path(__file__).with_name("memory-regions.py"))
    REGIONS = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(REGIONS)
    COMMANDS = ["1..200000", "Get-ChildItem -Recurse -File -Filter *.hx haxeon | ForEach-Object FullName",
                "Get-ChildItem -Recurse haxeon/stdlib, haxeon/packages"]


def terminal_line(command: str, marker: Path) -> str:
    if WINDOWS:
        return f"cd '{ROOT}'; {command}; New-Item -ItemType File '{marker}' | Out-Null\r"
    return f"cd {ROOT} && {command}; touch {marker}\n"


def library_variable() -> str:
    return "PATH" if os.name == "nt" else "DYLD_LIBRARY_PATH" if sys.platform == "darwin" else "LD_LIBRARY_PATH"


def environment(run: Path, sockets: Path) -> dict[str, str]:
    """An environment that reaches only this run's exohost and state."""
    env = dict(os.environ)
    for name in list(env):
        if name.startswith(("EXOSUIT_", "PRAGTICAL_")) and name not in ("EXOSUIT_MEMORY_CENSUS_SECONDS", "EXOSUIT_MEMORY_HEAP_CENSUS"):
            del env[name]
    credentials = run / "relay-credentials"
    credentials.mkdir(mode=0o700, parents=True, exist_ok=True)
    native = WINDOW.parent / "native"
    libraries = [HAXEON / "out", haxeon_paths.vm_dir(HAXEON)] + sorted(p for p in native.iterdir() if p.is_dir())
    inherited = os.environ.get(library_variable(), "")
    env.update({
        "XDG_STATE_HOME": str(run / "xdg-state"),
        "EXOSUIT_EXOHOST_HOME": str(sockets / "exohost"),  # its socket is in it
        "EXOSUIT_AGENT_STATE_HOME": str(sockets),
        "PRAGTICAL_PORTABLE": str(run / "portable"),
        "EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP": "1",
        "EXOSUIT_RELAY_TEST_CREDENTIALS_DIR": str(credentials),
        "EXOSUIT_EXOHOST_TRAY": "0",
        "EXOSUIT_EXOHOST_SCAN": "0",
        "EXOSUIT_AGENT_LAUNCHER": str(AGENT),
        "EXOSUIT_PROJECT_ROOT": str(ROOT),
        "EXOSUIT_MEMORY_STATS": str(run / "memory-stats"),
        "HAXEON_ROOT": str(HAXEON),
        "HAXEON_HOME": str(HAXEON),
        "HAXEON_SDK": str(HAXEON / "out" / "sdk"),
        library_variable(): os.pathsep.join([str(p) for p in libraries] + ([inherited] if inherited else [])),
    })
    # exohost refuses a home other users can read; on Windows it makes the home itself, private by its access list,
    # and refuses one that inherits its parent's.
    for folder in (run / "xdg-state", run / "portable") + (() if WINDOWS else (sockets / "exohost",)):
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        folder.chmod(0o700)
    return env


def ctl(env: dict[str, str], *arguments: str, timeout: float = 60) -> str:
    result = subprocess.run([sys.executable, str(ROOT / "scripts" / "exohost.py"), "--ctl", *arguments], env=env,
                            capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout)
    if result.returncode != 0:
        raise RuntimeError(f"exosuitctl {' '.join(arguments)}: {result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def call(env: dict[str, str], method: str, params: dict | None = None, timeout: float = 60) -> dict:
    return json.loads(ctl(env, "--output", "json", "call", method, json.dumps(params or {}), timeout=timeout))


def progress(text: str) -> None:
    print(f"{time.strftime('%H:%M:%S')} {text}", file=sys.stderr, flush=True)


def wait(what: str, check, seconds: float, step: float = 0.5):
    progress(f"waiting for {what}")
    deadline = time.time() + seconds
    while True:
        try:
            value = check()
        except Exception:  # noqa: BLE001 - not ready yet
            value = None
        if value:
            return value
        if time.time() > deadline:
            raise TimeoutError(f"timed out waiting for {what}")
        time.sleep(step)


def mentions(line: str, path: Path) -> bool:
    """Whether a command line names the path (Windows command lines may spell it with either slash)."""
    if WINDOWS:
        return str(path).replace("\\", "/").lower() in line.replace("\\", "/").lower()
    return str(path) in line


def children(pid: int) -> list[tuple[int, str]]:
    if WINDOWS:
        found = []
        try:
            for child in psutil.Process(pid).children(recursive=True):
                try:
                    found.append((child.pid, " ".join(child.cmdline())))
                except psutil.Error:
                    pass
        except psutil.Error:
            pass
        return found
    listed = subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout
    table = [line.split(None, 2) for line in listed.splitlines() if len(line.split(None, 2)) == 3]
    found, frontier = [], {pid}
    while frontier:
        nxt = set()
        for child, parent, command in table:
            if int(parent) in frontier and int(child) not in nxt:
                nxt.add(int(child))
                found.append((int(child), command))
        frontier = nxt
    return found


def command_line(pid: int) -> str:
    if WINDOWS:
        try:
            return " ".join(psutil.Process(pid).cmdline())
        except psutil.Error:
            return ""
    return subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout


def measure_process(pid: int) -> dict:
    out: dict = {"pid": pid}
    if WINDOWS:
        try:
            info = psutil.Process(pid).memory_info()
        except psutil.Error:
            return out
        for key, value in (("rss_mb", info.wset), ("private_mb", info.private), ("footprint_peak_mb", info.peak_wset),
                           ("private_peak_mb", info.peak_pagefile)):
            out[key] = round(value / 2**20, 1)
        return out
    rss = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    out["rss_mb"] = round(int(rss) / 1024, 1) if rss else None
    if sys.platform == "darwin":
        summary = subprocess.run(["vmmap", "--summary", str(pid)], capture_output=True, text=True, timeout=120).stdout
        for key, pattern in (("footprint_mb", r"Physical footprint:\s+([\d.]+)([KMG])"),
                             ("footprint_peak_mb", r"Physical footprint \(peak\):\s+([\d.]+)([KMG])")):
            match = re.search(pattern, summary)
            if match:
                out[key] = round(float(match.group(1)) * {"K": 1 / 1024, "M": 1, "G": 1024}[match.group(2)], 1)
        categories = subprocess.run(["footprint", "-f", "bytes", str(pid)], capture_output=True, text=True,
                                    timeout=120).stdout
        graphics = malloc = 0
        for line in categories.splitlines():
            fields = line.split()
            # "<dirty> B <clean> B <reclaimable> B <regions> <category>"
            if len(fields) >= 8 and fields[0].isdigit() and fields[1] == "B":
                name = " ".join(fields[7:])
                if "graphics" in name or name.startswith("IOSurface"):
                    graphics += int(fields[0])
                elif name.startswith("Malloc"):
                    malloc += int(fields[0])
        out["graphics_mb"] = round(graphics / 2**20, 1)
        out["malloc_mb"] = round(malloc / 2**20, 1)
    elif Path(f"/proc/{pid}/status").is_file():
        status = Path(f"/proc/{pid}/status").read_text()
        peak = re.search(r"VmHWM:\s+(\d+)", status)
        out["footprint_peak_mb"] = round(int(peak.group(1)) / 1024, 1) if peak else None
    return out


def gc(stats: dict) -> dict:
    result = {"gc_heap_mb": round(stats["heapBytes"] / 2**20, 1), "collections": stats["collections"]}
    renderer = stats.get("renderer")
    if renderer:
        # The window's renderer: GPU images (glyph atlas pages, uploaded images), render targets, and live resources.
        result["gpu_image_mb"] = round(renderer["imageBytes"] / 2**20, 1)
        result["gpu_target_mb"] = round(renderer["renderTargetBytes"] / 2**20, 1)
        result["gpu_raster_cache_mb"] = round(renderer["rasterCacheBytes"] / 2**20, 1)
        result["gpu_resources_live"] = int(renderer["resourcesLive"])
    return result


def service_stats(run: Path, pid: int) -> dict | None:
    path = run / "memory-stats" / f"service-{pid}.json"
    return json.loads(path.read_text()) if path.is_file() else None


def carries_state(pid: int, state: Path) -> bool:
    """Whether the process runs with this run's isolated state (EXOSUIT_AGENT_STATE_HOME), which every process the run
    starts inherits and the user's own Exosuit never has."""
    try:
        value = psutil.Process(pid).environ().get("EXOSUIT_AGENT_STATE_HOME")
    except psutil.Error:
        return False
    return bool(value) and os.path.normcase(os.path.normpath(value)) == os.path.normcase(os.path.normpath(str(state)))


def checkout_processes(state: Path, launcher: int | None = None) -> list[dict]:
    """Every process this run started, running from this checkout or the run's state (terminal hosts run from copies
    there), and the programs the terminal hosts run, with their memory (Windows). A process counts only when it runs
    from the run's state, carries the run's state in its environment, or descends from the run's launcher: the user's
    own Exosuit from the same checkout (or a worktree whose path starts with it) is never counted, so never killed."""
    if not WINDOWS:
        return []
    found, hosts = [], []
    roots = [str(ROOT).lower() + os.sep, str(state).lower() + os.sep]
    # HAXEON_ROOT may be a haxeon outside the checkout (or a junction to one): its hl.exe runs this checkout's programs.
    runtimes = [str(HAXEON.resolve()).lower() + os.sep]
    candidates, parents = [], {}
    for process in psutil.process_iter(["pid", "ppid", "exe", "cmdline"]):
        parents[process.info["pid"]] = process.info["ppid"]
        exe, arguments = process.info["exe"] or "", process.info["cmdline"] or []
        line = " ".join(arguments)
        local = any(exe.lower().startswith(root) for root in roots)
        runtime = any(exe.lower().startswith(root) for root in runtimes)
        if local or runtime:
            pid = process.info["pid"]
            candidates.append((pid, process.info["ppid"], exe, arguments, line,
                               exe.lower().startswith(roots[1]) or carries_state(pid, state)))
    # A runtime process the checkout's programs started (a language server) counts too, also through a process that is
    # not one (`haxeon lsp` runs the server as `cmd.exe /c hl.exe LspMain-*.hl`).
    ours = {pid for pid, _, _, _, _, named in candidates if named} | ({launcher} if launcher else set())

    def started_by_ours(pid: int) -> bool:
        seen = set()
        parent = parents.get(pid)
        while parent and parent not in seen:
            if parent in ours:
                return True
            seen.add(parent)
            parent = parents.get(parent)
        return False

    grew = True
    while grew:
        grew = False
        for pid, _, _, _, _, _ in candidates:
            if pid not in ours and started_by_ours(pid):
                ours.add(pid)
                grew = True
    for pid, _, exe, arguments, line, _ in candidates:
        if pid not in ours:
            continue
        role = ("window" if mentions(line, WINDOW) else "workspace service" if mentions(line, AGENT) else
                "exohost" if mentions(line, EXOHOST) else "terminal host" if "--terminal-host" in line else
                "compiler worker" if "compiler" in line else
                Path(arguments[1]).name if len(arguments) > 1 else Path(exe).name)
        entry = {"role": role, "command": line[:300]}
        entry.update(measure_process(pid))
        found.append(entry)
        if role == "terminal host":
            hosts.append(pid)
    for host in hosts:
        for pid, line in children(host):
            entry = {"role": "terminal program", "command": line[:300]}
            entry.update(measure_process(pid))
            found.append(entry)
    return found


def park_window(pid: int) -> bool:
    """Moves the process's top-level windows left of every monitor, without activating them (Windows)."""
    user32 = ctypes.windll.user32
    left = user32.GetSystemMetrics(76)  # SM_XVIRTUALSCREEN
    moved = []

    @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    def each(window, _):
        owner = wintypes.DWORD()
        user32.GetWindowThreadProcessId(window, ctypes.byref(owner))
        if owner.value == pid and user32.IsWindowVisible(window):
            rect = wintypes.RECT()
            user32.GetWindowRect(window, ctypes.byref(rect))
            # SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
            user32.SetWindowPos(window, None, left - (rect.right - rect.left) - 200, rect.top, 0, 0, 0x0001 | 0x0004 | 0x0010)
            moved.append(window)
        return True
    user32.EnumWindows(each, 0)
    return bool(moved)


def kill_tree(pid: int) -> None:
    if not WINDOWS:
        os.killpg(pid, 9)
        return
    try:
        root = psutil.Process(pid)
        for process in root.children(recursive=True) + [root]:
            try:
                process.kill()
            except psutil.Error:
                pass
    except psutil.Error:
        pass


def screen_locked() -> bool:
    if sys.platform != "darwin":
        return False
    shown = subprocess.run(["ioreg", "-n", "Root", "-d1"], capture_output=True, text=True).stdout
    return bool(re.search(r'"CGSSessionScreenIsLocked"\s*=\s*Yes', shown))


def scenario(index: int, out: Path, sockets: Path, settle: float, idle: float, census: bool,
             census_scenario: bool = False, regions: tuple[int, ...] = ()) -> dict:
    run = out / f"run-{index}"
    run.mkdir(parents=True, exist_ok=True)
    state = sockets / f"r{index}"
    shutil.rmtree(state, ignore_errors=True)
    state.mkdir(mode=0o700, parents=True)
    env = environment(run, state)
    result: dict = {"run": index, "screen_locked": screen_locked(), "phases": {}}
    log = open(run / "window.log", "w")
    # The window starts as scripts/run.py starts it (through `haxeon run`, which finds the build up to date).
    launcher = subprocess.Popen([sys.executable, str(ROOT / "scripts" / "run.py"), str(ROOT)], env=env, cwd=ROOT,
                                stdout=log, stderr=subprocess.STDOUT, start_new_session=not WINDOWS,
                                creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if WINDOWS else 0)
    started = time.time()
    exit_handle = None
    try:
        def window_pid() -> int | None:
            for pid, command in children(launcher.pid):
                if mentions(command, WINDOW):
                    return pid
            return None
        pid = wait("the window process", window_pid, 300, 1.0 if not WINDOWS else 0.1)
        # SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION: a handle that keeps the window's exit code readable.
        exit_handle = ctypes.windll.kernel32.OpenProcess(0x00100000 | 0x1000, False, pid) if WINDOWS else None
        tracing = None
        if regions and WINDOWS:  # the window's regions every few tenths of a second until the first snapshot
            import threading
            tracing = threading.Event()

            def trace() -> None:
                samples = result.setdefault("startup", [])
                while not tracing.is_set():
                    try:
                        found = REGIONS.breakdown(pid)
                    except OSError:
                        break
                    samples.append({"t": round(time.time() - started, 2), "totals": found["totals"],
                                    "groups": REGIONS.groups(found)})
                    time.sleep(0.2)
            threading.Thread(target=trace, daemon=True).start()
        if WINDOWS:
            result["window_parked"] = bool(wait("the window to park", lambda: park_window(pid), 60, 0.05))
        wait("the window", lambda: f"pid {pid} " in ctl(env, "list", timeout=10), 180, 1.0)
        result["phases"]["window"] = round(time.time() - started, 1)
        time.sleep(5)
        result["window_at"] = {"start": measure_process(pid)}
        if census_scenario:
            call(env, "exosuit.memory", {"census": "start"})

        def service() -> int | None:
            # The service may be the adopted warm spare (`--spare` on its command line): it is the one that serves,
            # which is the one writing memory stats.
            # exohost (detached, so not under the window) starts it; only this run's service writes this run's stats.
            for stats in (run / "memory-stats").glob("service-*.json"):
                child = int(stats.stem.split("-")[1])
                if mentions(command_line(child), AGENT):
                    return child
            return None
        def snapshot(label: str) -> None:
            # After a full collection: the process's numbers, the GC heap and the region breakdown (scripts/memory-regions.py).
            request = {"collect": True}
            if os.environ.get("EXOSUIT_MEMORY_HEAP_CENSUS"):  # what is alive, by owner and root path, into window.log
                request["heapCensus"] = label
            stats = call(env, "exosuit.memory", request)
            shot = measure_process(pid)
            shot["gc_heap_mb"] = round(stats["heapBytes"] / 2**20, 1)
            found = REGIONS.breakdown(pid, gpu=True, heap_walk=True)
            found["groups"] = REGIONS.groups(found)
            shot["regions"] = found
            result.setdefault("snapshots", {})[label] = shot
            progress(f"snapshot {label}: private {shot.get('private_mb')} MB, rss {shot.get('rss_mb')} MB, "
                     f"gc {shot['gc_heap_mb']} MB")
        if tracing:
            tracing.set()
        if regions:
            snapshot("files-0")
        for opened, name in enumerate(FILES, 1):
            ctl(env, "open", str(ROOT / name))
            if regions and opened in regions:
                time.sleep(3)
                snapshot(f"files-{opened}")
        result["phases"]["files"] = round(time.time() - started, 1)
        time.sleep(3)
        result["window_at"]["files"] = measure_process(pid)
        terminals = []
        for number, command in enumerate(COMMANDS):
            created = call(env, "exosuit.terminal.create")
            terminal = created.get("id") or created.get("result", {}).get("id")
            terminals.append(terminal)
            # The command marks its end with a file: `exosuit.terminal.read` shows only the screen's first rows.
            marker = run / f"terminal-{number}.done"
            wait("the terminal's prompt", lambda: any(row.strip() for row in call(env, "exosuit.terminal.read", {"id": terminal})["rows"]), 60)
            call(env, "exosuit.terminal.send", {"id": terminal, "text": terminal_line(command, marker)})
        for number in range(len(terminals)):
            try:
                wait(f"terminal {number}'s output", (run / f"terminal-{number}.done").is_file, 180, 1.0)
            except TimeoutError:
                result.setdefault("unfinished", []).append(number)
        result["phases"]["terminals"] = round(time.time() - started, 1)
        result["window_at"]["terminals"] = measure_process(pid)
        if census_scenario:
            try:
                call(env, "exosuit.memory", {"census": "dump", "path": str(run / "census-scenario.json")})
            except RuntimeError as error:
                # The window may exit during a large dump: record how (exit code) and stop the run here.
                result["census_dump_error"] = str(error)
                if exit_handle:
                    code = wintypes.DWORD()
                    ctypes.windll.kernel32.WaitForSingleObject(exit_handle, 10000)
                    ctypes.windll.kernel32.GetExitCodeProcess(exit_handle, ctypes.byref(code))
                    result["window_exit_code"] = code.value
                raise
        agent = wait("the workspace service", service, 30)
        time.sleep(settle)
        before_window = call(env, "exosuit.memory", {"census": "start"} if census else None)
        before_service = service_stats(run, agent)
        time.sleep(idle)
        after_window = call(env, "exosuit.memory", {"census": "dump", "path": str(run / "census-idle.json")} if census else None)
        after_service = service_stats(run, agent)
        window_now = measure_process(pid)
        window_now.update(gc(call(env, "exosuit.memory", {"collect": True, **({"heapCensus": "end"} if os.environ.get("EXOSUIT_MEMORY_HEAP_CENSUS") else {})})))
        window_now["collections"] = after_window["collections"]  # the ones the window ran, not the one asked for
        window_now["alloc_mb_s"] = round((after_window["allocatedBytes"] - before_window["allocatedBytes"]) / 2**20
                                         / (after_window["at"] - before_window["at"]), 3)
        window_now["alloc_mb"] = round(after_window["allocatedBytes"] / 2**20, 1)
        service_now = measure_process(agent)
        if after_service:
            service_now.update(gc(after_service))
            if before_service and after_service["at"] > before_service["at"]:
                service_now["alloc_mb_s"] = round((after_service["allocatedBytes"] - before_service["allocatedBytes"])
                                                  / 2**20 / (after_service["at"] - before_service["at"]), 3)
            service_now["alloc_mb"] = round(after_service["allocatedBytes"] / 2**20, 1)
        result["window"], result["service"] = window_now, service_now
        if regions:
            snapshot("end")
        result["processes"] = checkout_processes(state, launcher.pid)
        if regions:  # every other Exosuit process's regions too (exohost, services, terminal hosts, the launcher)
            for entry in result["processes"]:
                if entry["pid"] != pid and entry["role"] != "terminal program":
                    try:
                        found = REGIONS.breakdown(entry["pid"])
                        entry["regions"] = {"totals": found["totals"], "groups": REGIONS.groups(found)}
                    except OSError:
                        pass
    finally:
        (run / "result.json").write_text(json.dumps(result, indent=2))
        try:
            subprocess.run([sys.executable, str(ROOT / "scripts" / "exohost.py"), "quit"], env=env, capture_output=True,
                           timeout=60)
        except subprocess.TimeoutExpired:
            pass
        try:
            launcher.wait(30)
        except subprocess.TimeoutExpired:
            kill_tree(launcher.pid)
        log.close()
        if exit_handle:
            ctypes.windll.kernel32.CloseHandle(exit_handle)
        if WINDOWS:  # what `exohost quit` left: recorded, then stopped
            time.sleep(2)
            left = checkout_processes(state, launcher.pid if launcher.poll() is None else None)
            if left:
                result["left_running"] = left
                for entry in left:
                    kill_tree(entry["pid"])
    (run / "result.json").write_text(json.dumps(result, indent=2))
    return result


KEYS = ["rss_mb", "private_mb", "private_peak_mb", "footprint_mb", "footprint_peak_mb", "graphics_mb", "malloc_mb", "gc_heap_mb", "collections",
        "alloc_mb_s", "alloc_mb"]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--settle", type=float, default=20)
    parser.add_argument("--idle", type=float, default=10)
    parser.add_argument("--census", action="store_true")
    parser.add_argument("--census-scenario", action="store_true")
    parser.add_argument("--regions", action="store_true", help="Windows: region breakdowns at 0, 1, 5 and 10 files and at the end")
    parser.add_argument("--regions-at", default="1,5,10", help="with --regions: after how many opened files to snapshot")
    options = parser.parse_args()
    if options.regions and not WINDOWS:
        parser.error("--regions reads the window's memory regions with scripts/memory-regions.py, which needs Windows")
    for built in (WINDOW, AGENT, EXOHOST):
        if not built.is_file():
            print(f"{built} is not built; run python3 scripts/build.py", file=sys.stderr)
            return 127
    out = (options.out or ROOT / "build" / "memory-scenario" / time.strftime("%Y%m%d-%H%M%S")).resolve()
    out.mkdir(parents=True, exist_ok=True)
    named = os.environ.get("EXOSUIT_AGENT_STATE_HOME")
    sockets = Path(named) if named else Path(tempfile.mkdtemp(prefix="exm", dir=None if WINDOWS else "/tmp"))
    runs = []
    for index in range(1, options.runs + 1):
        result = scenario(index, out, sockets, options.settle, options.idle, options.census, options.census_scenario,
                          tuple(int(n) for n in options.regions_at.split(",")) if options.regions else ())
        runs.append(result)
        print(json.dumps({"run": index, "window": result.get("window"), "service": result.get("service"),
                          "screen_locked": result["screen_locked"], "unfinished": result.get("unfinished")}))
    summary = {"runs": len(runs), "screen_locked": any(r["screen_locked"] for r in runs)}
    for side in ("window", "service"):
        summary[side] = {}
        for key in KEYS:
            values = [r[side][key] for r in runs if r.get(side) and r[side].get(key) is not None]
            if values:
                summary[side][key] = round(statistics.median(values), 3)
    (out / "summary.json").write_text(json.dumps(summary, indent=2))
    print(json.dumps(summary, indent=2))
    print(f"results: {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
