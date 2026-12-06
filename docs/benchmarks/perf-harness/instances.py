"""Several isolated editors at once from one build, each driven over its own exohost's control plane.

Every instance has its own state, configuration, agent state, scratch, Claude/Codex homes and exohost home (so its own
exohost daemon, control pipe, workspace services and terminal hosts). Nothing is shared with the user's session or with
another instance, and nothing is built: the editor is the checkout's built graphical/build/host/main.hl, started
directly with hl (no `haxeon run`, no launch-plan.json, no compiler worker). Synthetic input only, so no screen lock
(measure.ps1's mutex) is taken and any number of instances run side by side (measure.ps1 leaves running instances
alone). Scenarios that move the real mouse (REAL_INPUT = True, main(run, real_input=True)) are refused: they still go
through measure.ps1. Windows open at the system's default size, as under measure.ps1 (--window tile tiles them 2x2).
Only one window is the active one; driven input makes the UI treat its window as active (SyntheticInput.activate).

    python -I instances.py start    --instance N [--scenario S] [--root CHECKOUT] [--ttl SECONDS]
    python -I instances.py run      --instance N --scenario S [--deadline SECONDS]
    python -I instances.py ctl      --instance N -- <exosuitctl arguments>      (list, status, open F, documents, ...)
    python -I instances.py snapshot --instance N [--file OUT.json]
    python -I instances.py metrics  --instance N
    python -I instances.py stop     --instance N
    python -I instances.py status
    python -I instances.py parallel --count N (--scenario S | --scenarios A,B,..) [--alone] [--stagger SECONDS]
                                    [--first N] [--deadline SECONDS] [--kill-one N --kill-after SECONDS]

`start` returns once the editor linked to its exohost and prints the instance as JSON; the instance's folder is
runs/par/inst-N (or --base). Each instance is held by a keeper process, which is its guard: it starts the editor with
the error mode the guard sets (loader errors and crashes exit instead of showing a dialog), closes any dialog an
instance's process shows anyway and stops the instance, and stops it at its TTL (default 240 s) or when `stop` asks.
Stopping is the window's own quit, then the instance's exohost `quit` (its services and terminal hosts), then a kill of
whatever of the instance's process trees is left; other instances and the user's own exohost are never touched.

`parallel` does start, run, metrics and stop for N instances at once (or one after another with --alone) and writes
runs/par/parallel-<time>.json: per instance the startup (launch to exohost link, launch to first frame, to workspace
attached, CPU seconds at the link, the window's startup timeline), the scenario's checks and time, the frame
intervals while the scenario ran (EXOSUIT_SWITCH_TRACE), memory of the editor and of the instance's whole process tree,
and the machine's CPU load before and during the run. --kill-one kills one instance's editor mid-run to check that the
others carry on.
Run it under the guard as well:

    pwsh -NoProfile -File docs/benchmarks/perf-harness/run-guarded.ps1 -TimeoutSeconds 400 -Exe python
        "-ArgLine:-I docs/benchmarks/perf-harness/instances.py parallel --count 4 --scenario par_smoke"
"""
import ctypes
import ctypes.wintypes as wt
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from gui_driver import Exohost, Failure, qpc, qpc_frequency  # noqa: E402

DEFAULT_ROOT = HERE.parents[2]
DEFAULT_BASE = HERE / "runs" / "par"
kernel32, user32 = ctypes.windll.kernel32, ctypes.windll.user32
SEM_FAILCRITICALERRORS, SEM_NOGPFAULTERRORBOX, SEM_NOOPENFILEERRORBOX = 0x1, 0x2, 0x8000
CREATE_NEW_PROCESS_GROUP, CREATE_NO_WINDOW = 0x200, 0x08000000
# Running instances, wherever their folders are: measure.ps1 leaves these processes (and what they started) alone when it
# stops a checkout's leftover editors and services.
REGISTRY = Path(tempfile.gettempdir()) / "exosuit-par-instances"  # GetTempPath's folder too (TMP first), as measure.ps1 reads it


def opt(args, name, default=None):
    return args[args.index(name) + 1] if name in args else default


def system_times():
    idle, kernel, user = wt.FILETIME(), wt.FILETIME(), wt.FILETIME()
    kernel32.GetSystemTimes(ctypes.byref(idle), ctypes.byref(kernel), ctypes.byref(user))
    value = lambda t: (t.dwHighDateTime << 32) | t.dwLowDateTime
    return value(idle), value(kernel) + value(user)


def cpu_busy(before, after):
    """Machine CPU busy % between two system_times() samples."""
    total = after[1] - before[1]
    return round(100.0 * (1 - (after[0] - before[0]) / total), 1) if total > 0 else None


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%S")


# ---- processes ------------------------------------------------------------------------------------------------------
class PROCESSENTRY32(ctypes.Structure):
    _fields_ = [("dwSize", wt.DWORD), ("cntUsage", wt.DWORD), ("th32ProcessID", wt.DWORD), ("th32DefaultHeapID", ctypes.c_size_t),
                ("th32ModuleID", wt.DWORD), ("cntThreads", wt.DWORD), ("th32ParentProcessID", wt.DWORD), ("pcPriClassBase", ctypes.c_long),
                ("dwFlags", wt.DWORD), ("szExeFile", ctypes.c_char * 260)]


def process_table():
    """{pid: (parent pid, exe name)} of every process now."""
    snap = kernel32.CreateToolhelp32Snapshot(0x2, 0)
    table = {}
    entry = PROCESSENTRY32()
    entry.dwSize = ctypes.sizeof(PROCESSENTRY32)
    ok = kernel32.Process32First(ctypes.c_void_p(snap), ctypes.byref(entry))
    while ok:
        table[entry.th32ProcessID] = (entry.th32ParentProcessID, entry.szExeFile.decode(errors="replace"))
        ok = kernel32.Process32Next(ctypes.c_void_p(snap), ctypes.byref(entry))
    kernel32.CloseHandle(ctypes.c_void_p(snap))
    return table


def creation_time(pid):
    handle = kernel32.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
    if not handle:
        return None
    try:
        times = [wt.FILETIME() for _ in range(4)]
        if not kernel32.GetProcessTimes(ctypes.c_void_p(handle), *[ctypes.byref(t) for t in times]):
            return None
        return (times[0].dwHighDateTime << 32) | times[0].dwLowDateTime
    finally:
        kernel32.CloseHandle(ctypes.c_void_p(handle))


def cpu_seconds(pid):
    """User + kernel CPU time a process used so far, in seconds, or None."""
    handle = kernel32.OpenProcess(0x1000, False, int(pid))
    if not handle:
        return None
    try:
        times = [wt.FILETIME() for _ in range(4)]
        if not kernel32.GetProcessTimes(ctypes.c_void_p(handle), *[ctypes.byref(t) for t in times]):
            return None
        value = lambda t: (t.dwHighDateTime << 32) | t.dwLowDateTime
        return round((value(times[2]) + value(times[3])) / 1e7, 2)
    finally:
        kernel32.CloseHandle(ctypes.c_void_p(handle))


def alive(pid, created=None):
    """Whether `pid` runs and (when `created` is given) is the same process that was recorded, not a reused id."""
    if not pid:
        return False
    handle = kernel32.OpenProcess(0x1000, False, int(pid))
    if not handle:
        return False
    try:
        code = wt.DWORD()
        if not kernel32.GetExitCodeProcess(ctypes.c_void_p(handle), ctypes.byref(code)) or code.value != 259:
            return False
    finally:
        kernel32.CloseHandle(ctypes.c_void_p(handle))
    return created is None or creation_time(int(pid)) == created


def descendants(roots, table=None):
    """The processes started by `roots` (and theirs), roots included, as far as parent links still say. A child's
    parent id is only trusted when the child started after the parent (Windows reuses ids)."""
    table = table or process_table()
    found, frontier = set(r for r in roots if r in table), [r for r in roots if r in table]
    born = {}
    while frontier:
        parent = frontier.pop()
        parent_born = born.setdefault(parent, creation_time(parent))
        for pid, (ppid, _) in table.items():
            if ppid == parent and pid not in found:
                child_born = creation_time(pid)
                if parent_born is None or child_born is None or child_born >= parent_born:
                    born[pid] = child_born
                    found.add(pid)
                    frontier.append(pid)
    return found


def kill(pid):
    handle = kernel32.OpenProcess(0x0001, False, int(pid))  # PROCESS_TERMINATE
    if handle:
        kernel32.TerminateProcess(ctypes.c_void_p(handle), 1)
        kernel32.CloseHandle(ctypes.c_void_p(handle))


class PMC(ctypes.Structure):
    _fields_ = [("cb", wt.DWORD), ("PageFaultCount", wt.DWORD), ("PeakWorkingSetSize", ctypes.c_size_t),
                ("WorkingSetSize", ctypes.c_size_t), ("QuotaPeakPagedPoolUsage", ctypes.c_size_t), ("QuotaPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t), ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                ("PagefileUsage", ctypes.c_size_t), ("PeakPagefileUsage", ctypes.c_size_t), ("PrivateUsage", ctypes.c_size_t)]


def memory(pid):
    """(working set, private bytes, peak working set) in MB, or None."""
    handle = kernel32.OpenProcess(0x1000 | 0x0010, False, int(pid))
    if not handle:
        return None
    try:
        counters = PMC()
        counters.cb = ctypes.sizeof(PMC)
        if not ctypes.windll.psapi.GetProcessMemoryInfo(ctypes.c_void_p(handle), ctypes.byref(counters), counters.cb):
            return None
        mb = 1024.0 * 1024.0
        return round(counters.WorkingSetSize / mb, 1), round(counters.PrivateUsage / mb, 1), round(counters.PeakWorkingSetSize / mb, 1)
    finally:
        kernel32.CloseHandle(ctypes.c_void_p(handle))


def dialogs_of(pids):
    """Visible top-level dialogs (#32770) owned by `pids`: (window, owner pid, title)."""
    found = []
    proc = ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)

    def visit(hwnd, _):
        if user32.IsWindowVisible(hwnd):
            owner = wt.DWORD()
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
            if owner.value in pids:
                name = ctypes.create_unicode_buffer(64)
                user32.GetClassNameW(hwnd, name, 64)
                if name.value == "#32770":
                    title = ctypes.create_unicode_buffer(512)
                    user32.GetWindowTextW(hwnd, title, 512)
                    found.append((hwnd, owner.value, title.value))
        return True
    user32.EnumWindows(proc(visit), 0)
    return found


# ---- an instance ----------------------------------------------------------------------------------------------------
class Instance:
    def __init__(self, number, base=None, root=None):
        self.number = int(number)
        self.base = Path(base or DEFAULT_BASE)
        self.dir = self.base / ("inst-%d" % self.number)
        self.root = Path(root or DEFAULT_ROOT).resolve()

    @property
    def info_path(self):
        return self.dir / "instance.json"

    def info(self):
        try:
            return json.loads(self.info_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return None

    def write_info(self, info):
        temporary = self.info_path.with_suffix(".tmp")
        temporary.write_text(json.dumps(info, indent=1), encoding="utf-8")
        os.replace(temporary, self.info_path)
        if info.get("keeper") == os.getpid():
            entry = REGISTRY / ("%d.json" % os.getpid())
            if info.get("phase") == "stopped" or info.get("phase") == "failed":
                try:
                    entry.unlink()
                except OSError:
                    pass
            else:
                REGISTRY.mkdir(parents=True, exist_ok=True)
                entry.write_text(json.dumps({"keeper": os.getpid(), "dir": str(self.dir),
                                             "pids": [p for p in (info.get("pid"), info.get("daemon")) if p]}))

    def environment(self):
        """The instance's environment: this process's, without the inherited EXOSUIT_*/HAXEON_* variables (they may name
        the user's exohost or another checkout), with the fixture's isolated roots and the editor's library path."""
        cleaned = {k: v for k, v in os.environ.items() if not k.upper().startswith(("EXOSUIT_", "HAXEON_", "PRAGTICAL_", "NK_"))}
        cleaned["HAXEON_ROOT"] = str(self.root / "haxeon")
        # The checkout a scenario drives (its exosuitctl, its build), which need not be the harness's own.
        cleaned["PAR_ROOT"] = cleaned["PORT_ROOT"] = str(self.root)
        try:
            cfg = json.loads((self.dir / "ENV.json").read_text(encoding="utf-8"))
            cleaned.update(cfg["env"])
        except (OSError, ValueError, KeyError):
            pass
        # Always the instance's own exohost, also before ENV.json exists (a failed fixture): never the user's default home.
        cleaned["EXOSUIT_EXOHOST_HOME"] = self.home()
        return cleaned

    def home(self):
        return str(self.dir / "exohost-home")

    def exohost(self):
        return Exohost(self.home())


def editor_command(root):
    sys.path.insert(0, str(root / "scripts"))
    from exohost import library_path, library_variable
    from haxeon_paths import hl as haxeon_hl
    haxeon = root / "haxeon"
    hl = haxeon_hl(haxeon)
    bytecode = root / "graphical" / "build" / "host" / "main.hl"
    if not bytecode.is_file():
        raise Failure("the editor is not built: %s" % bytecode)
    return hl, bytecode, library_variable(), lambda inherited: library_path(bytecode, hl, haxeon, inherited)


def load_scenario(name):
    import importlib.util
    path = HERE / "gui_scenarios" / (name + ".py")
    if not path.is_file():
        raise Failure("no scenario %s" % path)
    spec = importlib.util.spec_from_file_location("scenario_" + name, path)
    module = importlib.util.module_from_spec(spec)
    saved, sys.argv = sys.argv, [name]
    try:
        spec.loader.exec_module(module)
    finally:
        sys.argv = saved
    return module


def placement(number):
    """A window.conf line tiling instances over the primary monitor's work area, 2x2 per screen."""
    rect = wt.RECT()
    user32.SystemParametersInfoW(0x30, 0, ctypes.byref(rect), 0)  # SPI_GETWORKAREA
    w, h = (rect.right - rect.left) // 2, (rect.bottom - rect.top) // 2
    slot = (number - 1) % 4
    return "%d %d %d %d normal\n" % (rect.left + (slot % 2) * w, rect.top + (slot // 2) * h, w, h)


def remove_tree(path, attempts=20):
    for _ in range(attempts):
        if not path.exists():
            return True
        shutil.rmtree(path, ignore_errors=True)
        if not path.exists():
            return True
        time.sleep(0.5)
    return not path.exists()


# ---- the keeper: one per instance, holds it from launch to stop --------------------------------------------------------
def keep(inst, scenario, ttl):
    """Holds the instance; whatever ends it (stop, TTL, dialog, the editor's exit, an error here), cleanup runs."""
    kernel32.SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX)
    info = {"instance": inst.number, "keeper": os.getpid(), "keeper_created": creation_time(os.getpid()), "dir": str(inst.dir),
            "root": str(inst.root), "scenario": scenario, "home": inst.home(), "ttl": ttl, "phase": "fixture",
            "started_at": now_iso(), "qpc_frequency": qpc_frequency()}
    inst.write_info(info)
    log = open(inst.dir / "keeper.log", "a", encoding="utf-8")

    def note(text):
        log.write("[%s] %s\n" % (time.strftime("%H:%M:%S"), text))
        log.flush()
    held = {"editor": None}
    try:
        return hold(inst, scenario, ttl, info, note, held)
    except BaseException as error:  # noqa: BLE001  (TimeoutExpired, Failure, OSError, ...): the instance must not outlive us
        info.update(phase="stopping", reason="keeper error: %r" % error)
        note("keeper error: %r" % error)
        return 1
    finally:
        if info.get("phase") != "stopped":
            cleanup(inst, info, note, held["editor"])


def hold(inst, scenario, ttl, info, note, held):
    began = time.monotonic()
    env = inst.environment()
    fixture = subprocess.run([sys.executable, "-I", str(HERE / "gui_fixture.py"), "--root", str(inst.root), "--out", str(inst.dir),
                              "--scenario", scenario], env=env, capture_output=True, text=True, timeout=120)
    info["fixture_s"] = round(time.monotonic() - began, 2)
    if fixture.returncode != 0:
        info.update(phase="stopping", reason="fixture failed", error="fixture: " + (fixture.stderr + fixture.stdout)[-800:])
        inst.write_info(info)
        return 1
    cfg = json.loads((inst.dir / "ENV.json").read_text(encoding="utf-8"))
    window_conf = inst.dir / "state" / "window.conf"
    # The window opens where and as big as the system makes it, as under measure.ps1: scenarios check sizes against it
    # (p3_editor fails in a quarter-screen window). PAR_WINDOW=tile (--window tile) tiles instances 2x2 instead.
    if not window_conf.exists() and os.environ.get("PAR_WINDOW", "default") == "tile":
        window_conf.write_text(placement(inst.number))
    env = inst.environment()
    env.setdefault("EXOSUIT_SWITCH_TRACE", str(inst.dir / "switch.txt"))
    hl, bytecode, variable, libraries = editor_command(inst.root)
    env[variable] = libraries(env.get(variable, ""))
    env.update({"EXOSUIT_AGENT_LAUNCHER": str(inst.root / "agent" / "build" / "host" / "main.hl"),
                "EXOSUIT_HAXEON_CLI_PYTHON": sys.executable, "EXOSUIT_PROJECT_ROOT": str(inst.root),
                "NKUI_DUMP_ON_TEXT_LAYOUT_FAILURE": "0"})
    command = [str(hl), str(bytecode), *cfg.get("appArgs", [])] + ([cfg["open"]] if cfg.get("open") else [])
    out = open(inst.dir / "run.log", "w", encoding="utf-8", errors="replace")
    launch_qpc, launched = qpc(), time.monotonic()
    editor = held["editor"] = subprocess.Popen(command, cwd=str(inst.root / "graphical"), env=env, stdout=out, stderr=subprocess.STDOUT)
    info.update(phase="starting", pid=editor.pid, pid_created=creation_time(editor.pid), launch_qpc=launch_qpc, command=command)
    try:
        info["daemon"] = json.loads((inst.dir / "exohost-home" / "daemon.json").read_text())["pid"]
        info["daemon_created"] = creation_time(info["daemon"])
    except (OSError, ValueError, KeyError):
        info["daemon"] = None
    inst.write_info(info)
    note("editor pid %d: %s" % (editor.pid, " ".join(command)))
    exohost = inst.exohost()
    deadline = launched + ttl
    reason = None
    linked = False
    stop_file = inst.dir / "stop"
    last_dialog_check = 0.0
    while True:
        if editor.poll() is not None:
            reason = "editor exited (%s)" % editor.returncode
            break
        if stop_file.exists():
            reason = "stop requested"
            break
        if time.monotonic() > deadline:
            reason = "ttl %d s" % ttl
            break
        if not linked:
            try:
                found = exohost.instance_of(editor.pid)
            except Failure:
                found = None
            if found:
                linked = True
                info.update(phase="linked", instance_id=found, linked_s=round(time.monotonic() - launched, 2),
                            linked_cpu_s=cpu_seconds(editor.pid))
                if not info.get("daemon"):
                    try:
                        info["daemon"] = json.loads((inst.dir / "exohost-home" / "daemon.json").read_text())["pid"]
                        info["daemon_created"] = creation_time(info["daemon"])
                    except (OSError, ValueError, KeyError):
                        pass
                inst.write_info(info)
                note("linked as %s after %.2f s" % (found, info["linked_s"]))
            elif time.monotonic() - launched > 120:
                reason = "the editor did not link to its exohost in 120 s"
                break
        if time.monotonic() - last_dialog_check > 1.0:
            last_dialog_check = time.monotonic()
            pids = descendants([p for p in (editor.pid, info.get("daemon")) if p])
            boxes = dialogs_of(pids)
            if boxes:
                for hwnd, owner, title in boxes:
                    note("dialog of pid %d: %s" % (owner, title))
                    user32.PostMessageW(hwnd, 0x0010, 0, 0)
                info["dialogs"] = [title for _, _, title in boxes]
                reason = "dialog: " + "; ".join(title for _, _, title in boxes)
                break
        time.sleep(0.25)
    note("stopping: " + reason)
    info.update(phase="stopping", reason=reason)
    inst.write_info(info)
    out.close()
    return 0


def cleanup(inst, info, note, editor=None):
    """Quits the window, then the instance's exohost (its services and terminal hosts), then kills what is left of the
    instance's own process trees. Only processes this instance started are touched."""
    exohost = inst.exohost()
    pid = info.get("pid")
    if not info.get("daemon"):  # the fixture started a daemon that the instance had not recorded yet
        try:
            info["daemon"] = json.loads((inst.dir / "exohost-home" / "daemon.json").read_text())["pid"]
            info["daemon_created"] = creation_time(info["daemon"])
        except (OSError, ValueError, KeyError):
            pass

    def own_roots():
        """The editor and the daemon, only while each is still the process that was recorded (ids are reused)."""
        return [p for p, created in ((pid, info.get("pid_created")), (info.get("daemon"), info.get("daemon_created")))
                if p and created and alive(p, created)]
    roots = own_roots()
    tree = descendants(roots) if roots else set()
    born = {p: creation_time(p) for p in tree}
    if pid and alive(pid, info.get("pid_created")) and info.get("instance_id"):
        try:
            exohost.control("exosuit.quit", {"mode": "recover"}, {"instance_id": info["instance_id"]}, 10)
        except Failure as failure:
            note("quit: %s" % failure)
        end = time.monotonic() + 10
        while time.monotonic() < end and alive(pid, info.get("pid_created")):
            time.sleep(0.2)
    if (inst.dir / "exohost-home" / "daemon.json").exists():
        sys.path.insert(0, str(inst.root / "scripts"))
        from exohost import library_path, library_variable
        from haxeon_paths import hl as haxeon_hl
        hl, exo = haxeon_hl(inst.root / "haxeon"), inst.root / "exohost" / "build" / "host" / "main.hl"
        env = inst.environment()  # names the instance's own exohost home, never the user's
        variable = library_variable()
        env[variable] = library_path(exo, hl, inst.root / "haxeon", env.get(variable, ""))  # exohost's own native libraries
        try:
            done = subprocess.run([str(hl), str(exo), "quit"], env=env, capture_output=True, text=True, timeout=30)
            note("exohost quit -> %d %s" % (done.returncode, (done.stdout + done.stderr).strip()[-300:]))
        except subprocess.TimeoutExpired:
            note("exohost quit timed out")
    roots = own_roots()
    for p in descendants(roots) if roots else set():
        born.setdefault(p, creation_time(p))
    born.pop(os.getpid(), None)
    left = [p for p, created in born.items() if created and alive(p, created)]
    for p in left:
        kill(p)
    if editor is not None:
        try:
            editor.wait(10)
        except subprocess.TimeoutExpired:
            pass
    info.update(phase="stopped", stopped_at=now_iso(), killed=sorted(left))
    inst.write_info(info)
    try:  # a keeper that died left its entry; nothing of the instance runs any more
        (REGISTRY / ("%d.json" % info.get("keeper", 0))).unlink()
    except OSError:
        pass
    note("stopped; killed %s" % sorted(left))


# ---- commands -------------------------------------------------------------------------------------------------------
def refuse_real_input(scenario):
    """Scenarios that send OS input (the real mouse and keyboard) run only through measure.ps1, under its screen lock."""
    module = load_scenario(scenario)
    if getattr(module, "REAL_INPUT", False) or "real_input=True" in (HERE / "gui_scenarios" / (scenario + ".py")).read_text(encoding="utf-8"):
        raise Failure("%s moves the real mouse: run it through measure.ps1, one at a time" % scenario)


def start(inst, scenario="par_smoke", ttl=240, wait=150):
    refuse_real_input(scenario)
    previous = inst.info()
    if previous and previous.get("phase") not in ("stopped", "failed"):
        stop(inst)
    if not remove_tree(inst.dir):
        raise Failure("cannot clear %s (a process of an earlier instance still holds it)" % inst.dir)
    inst.dir.mkdir(parents=True)
    keeper_log = open(inst.dir / "keeper.out", "w")
    keeper = subprocess.Popen([sys.executable, "-I", str(Path(__file__).resolve()), "_keep", "--instance", str(inst.number),
                               "--base", str(inst.base), "--root", str(inst.root), "--scenario", scenario, "--ttl", str(ttl)],
                              stdout=keeper_log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                              creationflags=CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW)
    end = time.monotonic() + wait
    while time.monotonic() < end:
        info = inst.info() or {}
        if info.get("phase") in ("linked", "stopping", "stopped", "failed"):
            return info
        if keeper.poll() is not None:
            break
        time.sleep(0.2)
    info = inst.info() or {}
    if info.get("phase") != "linked":
        info.setdefault("error", "the instance did not link in %d s" % wait)
    return info


def stop(inst, wait=60):
    info = inst.info()
    if not info:
        return {"instance": inst.number, "phase": "absent"}
    keeper_alive = lambda: info.get("keeper_created") and alive(info.get("keeper"), info.get("keeper_created"))
    if info.get("phase") in ("stopped", "failed") and not keeper_alive():
        return info
    if keeper_alive():
        (inst.dir / "stop").write_text("stop")
        end = time.monotonic() + wait
        while time.monotonic() < end and keeper_alive():
            time.sleep(0.2)
        if keeper_alive():
            kill(info["keeper"])
    current = inst.info() or info
    if current.get("phase") != "stopped":  # the keeper died or was killed before its own cleanup finished
        cleanup(inst, current, lambda text: None)
    return inst.info()


def run_scenario(inst, scenario, deadline=100, label=None):
    refuse_real_input(scenario)
    info = inst.info() or {}
    if info.get("phase") != "linked":
        raise Failure("instance %d is not running (%s)" % (inst.number, info.get("phase")))
    out = inst.dir / ("result" if label is None else "result-" + label)
    env = inst.environment()
    began_qpc, began = qpc(), time.monotonic()
    with open(inst.dir / ("scenario-%s.log" % scenario), "w", encoding="utf-8", errors="replace") as log:
        try:
            done = subprocess.run([sys.executable, "-I", str(HERE / "gui_scenarios" / (scenario + ".py")), "--pid", str(info["pid"]),
                                   "--out", str(out), "--deadline", str(deadline), "--wait-window", "60"],
                                  env=env, stdout=log, stderr=subprocess.STDOUT, timeout=deadline + 60)
            code = done.returncode
        except subprocess.TimeoutExpired:
            code = 124
    ended_qpc = qpc()
    try:
        results = json.loads((out / "results.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        results = {"results": []}
    checks = results.get("results", [])
    return {"exit": code, "seconds": round(time.monotonic() - began, 2), "checks": len(checks),
            "failed": [c["check"] + (" -- " + c.get("note", "") if c.get("note") else "") for c in checks if not c.get("ok")],
            "began_qpc": began_qpc, "ended_qpc": ended_qpc, "out": str(out)}


def frame_ticks(inst):
    try:
        with open(inst.dir / "switch.txt", encoding="utf-8") as f:
            return [int(p[1]) for p in (line.split(" ", 2) for line in f) if len(p) >= 2 and p[0] == "R" and p[1].isdigit()]
    except OSError:
        return []


def percentile(values, q):
    values = sorted(values)
    return values[min(len(values) - 1, int(round(q * (len(values) - 1))))] if values else None


def metrics(inst, span=None):
    info = inst.info() or {}
    result = {"instance": inst.number}
    pid = info.get("pid")
    if pid and alive(pid, info.get("pid_created")):
        result["editor_mb"] = memory(pid)
        result["editor_cpu_s"] = cpu_seconds(pid)
        table = process_table()
        tree = descendants([p for p in (pid, info.get("daemon")) if p], table)
        per = {}
        total_ws = total_private = 0.0
        for p in tree:
            m = memory(p)
            if m:
                name = table.get(p, (0, "?"))[1]
                per.setdefault(name, [0, 0.0])
                per[name][0] += 1
                per[name][1] += m[0]
                total_ws += m[0]
                total_private += m[1]
        result["tree"] = {"processes": len(tree), "working_set_mb": round(total_ws, 1), "private_mb": round(total_private, 1),
                          "by_exe": {k: {"count": v[0], "working_set_mb": round(v[1], 1)} for k, v in per.items()}}
    ticks = frame_ticks(inst)
    frequency = info.get("qpc_frequency") or qpc_frequency()
    if ticks and info.get("launch_qpc"):
        result["first_frame_s"] = round((ticks[0] - info["launch_qpc"]) / frequency, 2)
    result["linked_s"] = info.get("linked_s")
    result["linked_cpu_s"] = info.get("linked_cpu_s")
    result["fixture_s"] = info.get("fixture_s")
    if span and ticks:
        inside = [t for t in ticks if span[0] <= t <= span[1]]
        gaps = [(b - a) * 1000.0 / frequency for a, b in zip(inside, inside[1:])]
        result["frames"] = {"count": len(inside), "per_s": round(len(inside) / ((span[1] - span[0]) / frequency), 2),
                            "gap_ms_p50": round(percentile(gaps, 0.5), 1) if gaps else None,
                            "gap_ms_p90": round(percentile(gaps, 0.9), 1) if gaps else None,
                            "gap_ms_max": round(max(gaps), 1) if gaps else None}
    return result


def ctl(inst, arguments, timeout=60):
    env = inst.environment()
    return subprocess.run([sys.executable, str(inst.root / "scripts" / "exohost.py"), "--ctl", *arguments], env=env,
                          capture_output=True, text=True, timeout=timeout)


def whole_run(number, base, root, scenario, ttl, deadline, results, lock):
    inst = Instance(number, base, root)
    record = {"instance": number, "scenario_name": scenario}
    try:
        began = time.monotonic()
        info = start(inst, scenario, ttl)
        record["start_s"] = round(time.monotonic() - began, 2)
        if info.get("phase") != "linked":
            record["error"] = info.get("error") or info.get("reason") or info.get("phase")
            return
        run = run_scenario(inst, scenario, deadline)
        record["startup_marks_ms"] = startup_marks(inst)
        record["scenario"] = {k: v for k, v in run.items() if k not in ("began_qpc", "ended_qpc")}
        record["metrics"] = metrics(inst, (run["began_qpc"], run["ended_qpc"]))
        attached = attached_seconds(inst)
        if attached is not None:
            record["metrics"]["attached_s"] = attached
    except Exception as error:  # noqa: BLE001
        record["error"] = repr(error)
    finally:
        final = stop(inst) or {}
        record["stopped"] = final.get("phase")
        record["stop_reason"] = final.get("reason")
        record["killed_left"] = final.get("killed")
        with lock:
            results.append(record)


def startup_marks(inst):
    """The window's own startup timeline (ConnectTimeline, ms since its start): first time of each mark up to the
    workspace being attached, to see which phase grows when instances start together."""
    info = inst.info() or {}
    try:
        state = inst.exohost().control("exosuit.state.get", {}, {"instance_id": info.get("instance_id")}, 10)["state"]
    except (Failure, KeyError):
        return None
    marks = {}
    for entry in state.get("timeline") or []:
        marks.setdefault(entry["event"], entry["t"])
    return {k: v for k, v in marks.items() if not k.startswith("terminal") and k not in ("tab-file-read", "new-agent-session")}


def attached_seconds(inst):
    """Launch -> the window attached to its workspace, from the scenario's own `attached` mark when it left one."""
    info = inst.info() or {}
    try:
        mark = json.loads((inst.dir / "result" / "marks.json").read_text())["attached_qpc"]
        return round((mark - info["launch_qpc"]) / info["qpc_frequency"], 2)
    except (OSError, ValueError, KeyError, TypeError):
        return None


def parallel(args):
    count = int(opt(args, "--count", 3))
    scenario = opt(args, "--scenario", "par_smoke")
    # --scenarios a,b,c: instance i runs the i-th (round robin), so different scenarios run side by side.
    scenarios = (opt(args, "--scenarios") or scenario).split(",")
    base, root = opt(args, "--base"), opt(args, "--root")
    ttl, deadline = int(opt(args, "--ttl", 240)), int(opt(args, "--deadline", 100))
    stagger = float(opt(args, "--stagger", 0))
    alone = "--alone" in args
    first = int(opt(args, "--first", 1))
    results, lock = [], threading.Lock()
    quiet = system_times()
    time.sleep(1.0)
    load_before = cpu_busy(quiet, system_times())
    began, cpu_began = time.monotonic(), system_times()
    victim = opt(args, "--kill-one")
    if victim is not None:
        # Kills instance N's editor (not its keeper) after --kill-after seconds: the other instances must not notice.
        def assassin(number=int(victim), after=float(opt(args, "--kill-after", 40))):
            time.sleep(after)
            info = Instance(number, base, root).info() or {}
            if alive(info.get("pid"), info.get("pid_created")):
                kill(info["pid"])
                print("killed instance %d's editor (pid %d) at %.0f s" % (number, info["pid"], time.monotonic() - began), flush=True)
        threading.Thread(target=assassin, daemon=True).start()
    if alone:
        for index in range(count):
            whole_run(first + index, base, root, scenarios[index % len(scenarios)], ttl, deadline, results, lock)
    else:
        threads = []
        for index in range(count):
            thread = threading.Thread(target=whole_run, args=(first + index, base, root, scenarios[index % len(scenarios)], ttl, deadline,
                                                              results, lock))
            thread.start()
            threads.append(thread)
            if stagger:
                time.sleep(stagger)
        for thread in threads:
            thread.join(ttl + 120)
    results.sort(key=lambda r: r["instance"])
    summary = {"time": now_iso(), "mode": "alone" if alone else "parallel", "count": count, "scenario": ",".join(scenarios),
               "root": str(Path(root or DEFAULT_ROOT).resolve()), "seconds": round(time.monotonic() - began, 1),
               "cpu_busy_before": load_before, "cpu_busy_during": cpu_busy(cpu_began, system_times()),
               "killed_one": int(victim) if victim is not None else None,
               "passed": sum(1 for r in results if r.get("scenario", {}).get("exit") == 0 and not r.get("error")),
               "instances": results}
    target = Path(base or DEFAULT_BASE) / ("parallel-%s-%s-%d.json" % (time.strftime("%H%M%S"), summary["mode"], count))
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(summary, indent=1))
    print_summary(summary)
    print("written " + str(target))
    # With --kill-one, every instance but the victim must pass; the victim's own result does not count.
    survivors = [r for r in results if victim is None or r["instance"] != int(victim)]
    ok = len(survivors) == count - (0 if victim is None else 1) and all(
        r.get("scenario", {}).get("exit") == 0 and not r.get("error") for r in survivors)
    return 0 if ok else 1


def print_summary(summary):
    print("%s x%d %s: %d passed, %.0f s (machine CPU busy %s%% before, %s%% during)" % (summary["mode"], summary["count"], summary["scenario"],
          summary["passed"], summary["seconds"], summary.get("cpu_busy_before"), summary.get("cpu_busy_during")))
    for r in summary["instances"]:
        m = r.get("metrics", {})
        s = r.get("scenario", {})
        frames = m.get("frames") or {}
        print("  inst %d [%s]: start %s s, linked %s s, first frame %s s, attached %s s | scenario exit %s in %s s, failed %s | "
              "frames %s/s gap p50 %s p90 %s max %s ms | editor ws/private %s MB, tree %s MB (%s procs) %s"
              % (r["instance"], r.get("scenario_name"), r.get("start_s"), m.get("linked_s"), m.get("first_frame_s"), m.get("attached_s"), s.get("exit"),
                 s.get("seconds"), s.get("failed"), frames.get("per_s"), frames.get("gap_ms_p50"), frames.get("gap_ms_p90"),
                 frames.get("gap_ms_max"), (m.get("editor_mb") or [None, None])[:2], (m.get("tree") or {}).get("working_set_mb"),
                 (m.get("tree") or {}).get("processes"), ("ERROR " + r["error"]) if r.get("error") else ""))


def status(base):
    rows = []
    for folder in sorted(Path(base or DEFAULT_BASE).glob("inst-*")):
        try:
            info = json.loads((folder / "instance.json").read_text())
        except (OSError, ValueError):
            continue
        rows.append({"instance": info.get("instance"), "phase": info.get("phase"), "pid": info.get("pid"),
                     "editor_alive": alive(info.get("pid"), info.get("pid_created")), "keeper_alive": bool(info.get("keeper_created")) and alive(info.get("keeper"), info.get("keeper_created")),
                     "instance_id": info.get("instance_id"), "home": info.get("home"), "reason": info.get("reason")})
    return rows


def main():
    args = sys.argv[1:]
    if opt(args, "--window"):
        os.environ["PAR_WINDOW"] = opt(args, "--window")  # the keepers inherit it
    if not args:
        print(__doc__)
        return 2
    command = args[0]
    base, root = opt(args, "--base"), opt(args, "--root")
    if command == "_keep":
        inst = Instance(opt(args, "--instance"), base, root)
        return keep(inst, opt(args, "--scenario", "par_smoke"), int(opt(args, "--ttl", 240)))
    if command == "parallel":
        return parallel(args)
    if command == "status":
        print(json.dumps(status(base), indent=1))
        return 0
    number = opt(args, "--instance")
    if number is None:
        print("--instance N is required", file=sys.stderr)
        return 2
    inst = Instance(number, base, root)
    if root is None and command != "start" and (inst.info() or {}).get("root"):
        inst = Instance(number, base, inst.info()["root"])  # the checkout the instance was started from
    try:
        if command == "start":
            info = start(inst, opt(args, "--scenario", "par_smoke"), int(opt(args, "--ttl", 240)))
            print(json.dumps(info, indent=1))
            return 0 if info.get("phase") == "linked" else 1
        if command == "stop":
            print(json.dumps(stop(inst), indent=1))
            return 0
        if command == "run":
            result = run_scenario(inst, opt(args, "--scenario"), int(opt(args, "--deadline", 100)), opt(args, "--label"))
            result["metrics"] = metrics(inst, (result.pop("began_qpc"), result.pop("ended_qpc")))
            print(json.dumps(result, indent=1))
            return result["exit"]
        if command == "metrics":
            print(json.dumps(metrics(inst), indent=1))
            return 0
        if command == "snapshot":
            info = inst.info() or {}
            snap = inst.exohost().control("exosuit.ui.snapshot", {"state": True}, {"instance_id": info.get("instance_id")}, 15)
            target = opt(args, "--file") or str(inst.dir / "snapshot.json")
            Path(target).write_text(json.dumps(snap, indent=1))
            print(target)
            return 0
        if command == "ctl":
            rest = args[args.index("--") + 1:] if "--" in args else []
            info = inst.info() or {}
            if "--instance" not in rest and info.get("instance_id"):
                rest = ["--instance", info["instance_id"]] + rest
            done = ctl(inst, rest)
            sys.stdout.write(done.stdout)
            sys.stderr.write(done.stderr)
            return done.returncode
    except Failure as failure:
        print("error: %s" % failure, file=sys.stderr)
        return 1
    print("unknown command " + command, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
