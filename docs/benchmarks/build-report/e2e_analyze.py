#!/usr/bin/env python3
"""Turns a cold-e2e.ps1 run folder into one Perfetto trace (trace.json) and a report (report.md, report.json).

Inputs, all in the run folder:
  build.log      every build output line, "<unix ms> <text>" (stamped-build.ps1)
  trace.etl      the kernel ETW trace (etw-helper.ps1); dumped to text with xperf's dumper, cached as etl-dump.txt
  cpu.csv        per-core CPU, 1 s (typeperf), used when there is no kernel trace
  trees/         every .ninja_log / build.ninja / CMakeCache.txt of the checkout, copied after the build
  meta.json      the run's facts

The kernel trace gives every process with its exact start, end, parent and command line, and per process: CPU time
(1 ms samples), time spent waiting by wait reason, who readied its threads, disk and file I/O, hard faults. From the
process tree it derives the build's stages and the critical path (the chain of processes the build waited on).

Usage: e2e_analyze.py <run folder> [--xperf <path>]
"""

from __future__ import annotations

import csv
import json
import os
import re
import subprocess
import sys
from collections import Counter, defaultdict
from pathlib import Path

# Long-lived helpers a build starts that outlive the work they were started for.
DETACHED = {"mspdbsrv.exe", "vctip.exe"}
# Kinds of process that are detached however long they live: the resident compiler worker serves the haxeon CLI that
# started it, then idles until its idle timeout. Its compile work is real (and counted as CPU), but its lifetime is not
# the work's: the CLI waits for each compile, so the CLI's span already covers it.
DETACHED_KINDS = {"haxeon compiler worker (resident)"}
# A stage's top process (build.py for the app builds) that outlives its last child by at least this long, using almost no
# CPU meanwhile, was waiting to exit (for a pipe a detached process still held open): that tail is its own row.
EXIT_WAIT_MIN_MS = 1000
EXIT_WAIT_MAX_CPU_SHARE = 0.05
XPERF = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Windows Kits/10/Windows Performance Toolkit/xperf.exe"
BUCKET_US = 100_000  # utilization buckets: 100 ms
# A run is noisy when programs outside the build used more CPU during it than this share of the build's own CPU.
NOISY_OUTSIDE_SHARE = 0.25


# ----------------------------------------------------------------------------------------------------------------------
# Kernel trace


def dump_etl(run: Path, xperf: Path) -> Path | None:
    etl = run / "trace.etl"
    dump = run / "etl-dump.txt"
    if dump.exists() and dump.stat().st_size > 0:
        return dump
    if not etl.exists():
        return None
    print(f"dumping {etl} ({etl.stat().st_size // (1 << 20)} MB) with xperf...", flush=True)
    with open(dump, "w", encoding="utf-8", errors="replace") as out:
        status = subprocess.run([str(xperf), "-i", str(etl), "-quiet", "-tle", "-tti", "-a", "dumper"], stdout=out,
                                stderr=subprocess.PIPE, text=True, errors="replace").returncode
    if status != 0:
        print(f"xperf dumper exit {status}", file=sys.stderr)
    stats = run / "etl-tracestats.txt"
    with open(stats, "w", encoding="utf-8", errors="replace") as out:
        subprocess.run([str(xperf), "-i", str(etl), "-quiet", "-tle", "-tti", "-a", "tracestats"], stdout=out,
                       stderr=subprocess.STDOUT, text=True, errors="replace")
    return dump


def split_fields(line: str) -> list[str]:
    """xperf dumper lines are comma-separated; command lines and paths are double-quoted and may hold commas."""
    return [field.strip() for field in next(csv.reader([line], skipinitialspace=True))]


PROCESS_REF = re.compile(r"^(.*) \(\s*(\d+)\)$")


def process_ref(text: str) -> tuple[str, int]:
    match = PROCESS_REF.match(text.strip())
    if match:
        return match.group(1).strip(), int(match.group(2))
    return text.strip(), -1


class Etw:
    """What the kernel trace says, keyed by (pid, start time) since pids are reused."""

    def __init__(self) -> None:
        self.headers: dict[str, list[str]] = {}
        self.processes: dict[tuple[int, int], dict] = {}
        self.live: dict[int, tuple[int, int]] = {}  # pid -> key of the process that has it now
        self.threads: dict[int, tuple[int, int]] = {}  # tid -> process key
        self.cpu_samples: Counter = Counter()  # process key -> 1 ms samples
        self.busy = defaultdict(lambda: defaultdict(int))  # bucket -> cpu -> non-idle samples
        self.cpus = set()
        self.wait_us = defaultdict(Counter)  # process key -> wait reason -> us waited (switch out to switch in)
        self.ready_us = Counter()  # process key -> us between readied and running (CPU contention)
        self.readied_by = defaultdict(Counter)  # process key -> readying process name -> count
        self.switched_out: dict[int, tuple[int, str]] = {}  # tid -> (time out, wait reason)
        self.readied_at: dict[int, int] = {}  # tid -> time readied
        self.disk = defaultdict(lambda: Counter())  # process key -> {readBytes, writeBytes, ioUs, ios}
        self.file_io = defaultdict(Counter)  # process key -> op -> count
        self.file_names = defaultdict(Counter)  # process key -> file -> ops (top files)
        self.hard_faults = Counter()
        # Per thread, keyed (process key, tid): a process's threads summed hide what its busy thread did (idle pool
        # threads add their whole life as WrQueue waits).
        self.thread_cpu = Counter()
        self.cpu_by_bucket = Counter()  # (process key, bucket) -> samples, for CPU inside a time window
        self.cpu_by_core = Counter()  # (process key, logical cpu) -> samples
        self.thread_by_core = Counter()  # (process key, tid, logical cpu) -> samples
        self.thread_ready = Counter()
        self.thread_wait = defaultdict(Counter)
        self.first = None
        self.last = 0
        self.unknown_events = Counter()

    def key_for_pid(self, pid: int) -> tuple[int, int] | None:
        return self.live.get(pid)

    def ensure_process(self, pid: int, name: str, t: int, *, ppid: int = -1, cmd: str = "", started: bool = False) -> tuple[int, int]:
        key = self.live.get(pid)
        if key is None or started:
            key = (pid, t if started else -1)
            self.processes[key] = {"pid": pid, "ppid": ppid, "name": name, "cmd": cmd, "start": t if started else None, "end": None}
            self.live[pid] = key
        return key

    def field(self, event: str, values: list[str], name: str, default: str = "") -> str:
        header = self.headers.get(event)
        if not header:
            return default
        try:
            return values[header.index(name)]
        except (ValueError, IndexError):
            return default

    # Events this analysis reads; every other line is skipped before it is split.
    WANTED = ("P-Start", "P-End", "P-DCStart", "T-Start", "T-DCStart", "T-End", "CSwitch", "ReadyThread", "SampledProfile",
              "DiskRead", "DiskWrite", "FileIoCreate", "FileIoRead", "FileIoWrite", "FileIoDelete", "FileIoRename",
              "FileIoDirEnum", "FileIoQueryInfo", "FileIoSetInfo", "FileIoCleanup", "FileIoClose", "HardFault")
    # Events whose fields may hold quoted text with commas (paths): split with the csv reader. The rest are plain.
    QUOTED = ("DiskRead", "DiskWrite", "HardFault")

    def feed(self, line: str) -> None:
        stripped = line.lstrip()
        comma = stripped.find(",")
        if comma <= 0:
            return
        event = stripped[:comma]
        if event not in self.WANTED:
            return
        rest = stripped[comma + 1:]
        if rest.lstrip().startswith("TimeStamp"):  # a header: the event's field names
            self.headers[event] = [event] + [f.strip() for f in rest.split(",")]
            return
        header = self.headers.get(event)
        if header is None:
            return
        if event in ("P-Start", "P-End", "P-DCStart"):
            # The command line is not quoted as one field and may hold commas: it runs from its column up to the two
            # package fields at the end.
            index = header.index("Command Line")
            parts = stripped.split(",", index)
            values = [x.strip() for x in parts[:index]] + [parts[index].rsplit(",", 2)[0].strip()]
        elif event in self.QUOTED or event.startswith("FileIo"):
            values = split_fields(stripped)
        else:
            values = [x.strip() for x in stripped.split(",")]
        try:
            t = int(values[1])
        except (ValueError, IndexError):
            return
        if self.first is None:
            self.first = t
        self.last = max(self.last, t)

        def get(name, default=""):
            try:
                return values[header.index(name)]
            except (ValueError, IndexError):
                return default

        if event in ("P-Start", "P-DCStart"):
            name, pid = process_ref(get("Process Name ( PID)"))
            ppid = int(get("ParentPID", "-1") or -1)
            key = self.ensure_process(pid, name, t, ppid=ppid, cmd=get("Command Line"), started=event == "P-Start")
            self.processes[key]["ppid"] = ppid
            self.processes[key]["cmd"] = get("Command Line")
        elif event == "P-End":
            name, pid = process_ref(get("Process Name ( PID)"))
            key = self.live.get(pid)
            if key is not None:
                self.processes[key]["end"] = t
                self.processes[key]["exit"] = get("Status")
        elif event in ("T-Start", "T-DCStart"):
            name, pid = process_ref(get("Process Name ( PID)"))
            tid = int(get("ThreadID", "-1") or -1)
            key = self.live.get(pid) or self.ensure_process(pid, name, t)
            self.threads[tid] = key
            self.switched_out.pop(tid, None)
            self.readied_at.pop(tid, None)
        elif event == "T-End":
            tid = int(get("ThreadID", "-1") or -1)
            self.threads.pop(tid, None)
            self.switched_out.pop(tid, None)
            self.readied_at.pop(tid, None)
        elif event == "SampledProfile":
            name, pid = process_ref(get("Process Name ( PID)"))
            cpu = int(get("CPU", "-1") or -1)
            self.cpus.add(cpu)
            if pid != 0:  # Idle
                key = self.live.get(pid) or self.ensure_process(pid, name, t)
                self.cpu_samples[key] += 1
                self.thread_cpu[(key, int(get("ThreadID", "-1") or -1))] += 1
                self.cpu_by_bucket[(key, t // BUCKET_US)] += 1
                self.cpu_by_core[(key, cpu)] += 1
                self.thread_by_core[(key, int(get("ThreadID", "-1") or -1), cpu)] += 1
                self.busy[t // BUCKET_US][cpu] += 1
        elif event == "CSwitch":
            new_name, new_pid = process_ref(get("New Process Name ( PID)"))
            old_name, old_pid = process_ref(get("Old Process Name ( PID)"))
            new_tid = int(get("New TID", "-1") or -1)
            old_tid = int(get("Old TID", "-1") or -1)
            if old_pid > 0:
                state = get("OldState")
                # A thread switched out while still Ready/Running was preempted: it waits for a CPU, not on something.
                reason = "Preempted" if state in ("Ready", "Running", "Standby") else (get("Wait Reason") or "?")
                self.switched_out[old_tid] = (t, reason)
            if new_pid > 0:
                key = self.live.get(new_pid) or self.ensure_process(new_pid, new_name, t)
                out = self.switched_out.pop(new_tid, None)
                readied = self.readied_at.pop(new_tid, None)
                thread = (key, new_tid)
                if out is not None:
                    if out[1] == "Preempted":
                        self.ready_us[key] += t - out[0]
                        self.thread_ready[thread] += t - out[0]
                    else:
                        waited_until = readied if readied is not None and readied >= out[0] else t
                        self.wait_us[key][out[1]] += waited_until - out[0]
                        self.thread_wait[thread][out[1]] += waited_until - out[0]
                        if readied is not None and readied >= out[0]:
                            self.ready_us[key] += max(0, t - readied)
                            self.thread_ready[thread] += max(0, t - readied)
        elif event == "ReadyThread":
            tid = int(get("Rdy TID", "-1") or -1)
            self.readied_at[tid] = t
            readier_name, _ = process_ref(get("Process Name ( PID)").strip('"'))
            target = self.threads.get(tid)
            if target is not None:
                self.readied_by[target][readier_name] += 1
        elif event in ("DiskRead", "DiskWrite"):
            name, pid = process_ref(get("Process Name ( PID)"))
            key = self.live.get(pid) or self.ensure_process(pid, name, t)
            stats = self.disk[key]
            try:
                stats["readBytes" if event == "DiskRead" else "writeBytes"] += int(get("IOSize", "0") or "0", 0)
                stats["ioUs"] += int(get("ElapsedTime", "0") or 0)
            except ValueError:
                pass
            stats["ios"] += 1
        elif event.startswith("FileIo"):
            name, pid = process_ref(get("Process Name ( PID)"))
            if pid > 0:
                key = self.live.get(pid) or self.ensure_process(pid, name, t)
                self.file_io[key][event] += 1
                path = get("FileName").strip('"')
                if path and event in ("FileIoCreate", "FileIoRead", "FileIoWrite"):
                    self.file_names[key][path] += 1
        elif event == "HardFault":
            name, pid = process_ref(get("Process Name ( PID)"))
            key = self.live.get(pid) or self.ensure_process(pid, name, t)
            self.hard_faults[key] += 1


def trace_start_unix(run: Path) -> float | None:
    """Unix ms of the kernel trace's time 0, from xperf's tracestats ("Start time (UTC) : 2026/12/01:06:33:37.7566599")."""
    from datetime import datetime, timezone
    stats = run / "etl-tracestats.txt"
    if not stats.exists():
        return None
    match = re.search(r"Start time \(UTC\)\s*:\s*(\d{4})/(\d\d)/(\d\d):(\d\d):(\d\d):(\d\d)\.(\d+)", stats.read_text(errors="replace"))
    if not match:
        return None
    y, mo, d, h, mi, sec, frac = match.groups()
    stamp = datetime(int(y), int(mo), int(d), int(h), int(mi), int(sec), tzinfo=timezone.utc).timestamp()
    return stamp * 1000 + float("0." + frac) * 1000


def read_etw(dump: Path) -> Etw:
    etw = Etw()
    with open(dump, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            try:
                etw.feed(line.rstrip("\n"))
            except Exception as error:  # one odd line must not lose the trace
                etw.unknown_events[f"parse error: {type(error).__name__}"] += 1
    return etw


# ----------------------------------------------------------------------------------------------------------------------
# Build log, ninja logs, typeperf


def read_build_log(run: Path) -> list[tuple[int, str]]:
    lines = []
    path = run / "build.log"
    if not path.exists():
        return lines
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        match = re.match(r"^(\d{13}) (.*)$", raw)
        if match:
            lines.append((int(match.group(1)), match.group(2)))
    return lines


def read_ninja_logs(run: Path) -> list[dict]:
    """Every .ninja_log under trees/: one entry per output, with start/end ms relative to that ninja run's start.
    A log holds several runs. Ninja appends an entry when an edge finishes, so within a run end times never decrease;
    a new run starts where they drop back."""
    edges = []
    for log in (run / "trees").rglob(".ninja_log"):
        tree = str(log.parent.relative_to(run / "trees")).replace("\\", "/")
        run_index, previous_end = 0, -1
        for line in log.read_text(encoding="utf-8", errors="replace").splitlines():
            if line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 4:
                continue
            start, end = int(parts[0]), int(parts[1])
            if end < previous_end:
                run_index += 1
            previous_end = end
            edges.append({"tree": tree, "run": run_index, "start": start, "end": end, "output": parts[3]})
    return edges


def read_typeperf(run: Path) -> list[tuple[int, list[float]]]:
    path = run / "cpu.csv"
    rows = []
    if not path.exists():
        return rows
    from datetime import datetime
    with open(path, encoding="utf-8", errors="replace") as handle:
        reader = csv.reader(handle)
        header = next(reader, None)
        if not header:
            return rows
        cores = [i for i, h in enumerate(header) if re.search(r"Processor\((\d+)\)", h)]
        for row in reader:
            try:
                stamp = datetime.strptime(row[0], "%m/%d/%Y %H:%M:%S.%f").timestamp() * 1000
                rows.append((int(stamp), [float(row[i]) if row[i].strip() else 0.0 for i in cores]))
            except (ValueError, IndexError):
                continue
    return rows


# ----------------------------------------------------------------------------------------------------------------------
# Classification


def classify(process: dict) -> str:
    """The build stage a process belongs to, from its own command line (children inherit their parent's stage)."""
    name = process["name"].lower()
    cmd = (process.get("cmd") or "").replace("\\", "/").lower()
    if "bootstrap.cmake" in cmd:
        return "bootstrap"
    if name.startswith("cmake") and "--preset" in cmd and "--build" in cmd:
        return "haxeon native build"
    if name.startswith("cmake") and "--preset" in cmd:
        return "haxeon native configure"
    if name.startswith("python") and "scripts/build.py" in cmd:
        return "app builds"
    if name.startswith("hl") and "haxeon-cli.hl" in cmd and " build " in f" {cmd} ":
        match = re.search(r"--project\s+\"?([^\"]+?)/haxeon\.json", cmd)
        if match:
            parts = match.group(1).rstrip("/").split("/")
            project = "/".join(parts[-2:]) if parts[-1] == "terminal-host" else parts[-1]
            return f"app: {project}"
    return ""


def kind_of(process: dict) -> str:
    """What sort of work a process is, for the report's breakdowns."""
    name = process["name"].lower()
    cmd = (process.get("cmd") or "").replace("\\", "/").lower()
    if name == "haxe.exe":
        return "stock Haxe compile"
    if name == "hl.exe" and "bootstrap/compiler.hl" in cmd:
        return "haxeon compiler (self-hosted)"
    if name == "hl.exe" and re.search(r"/(haxeon|caches)/compiler/[^ \"]+\.hl\"? \"?[^ ]+\.json", cmd):
        # The resident compiler worker (CompilerClient): `hl <session dir>/<version>.hl <state>.json`. It compiles every
        # project of a default (not self-hosted) build and outlives the build, so it is detached from stages.
        return "haxeon compiler worker (resident)"
    if name == "hl.exe" and "haxeon-cli.hl" in cmd:
        return "haxeon CLI"
    if name == "hl.exe":
        return "HashLink program"
    if name in ("cl.exe", "clang-cl.exe"):
        return "C/C++ compile"
    if name in ("link.exe", "lib.exe"):
        return "link / archive"
    if name == "ccache.exe":
        return "ccache"
    if name == "ninja.exe":
        return "ninja"
    if name == "cmake.exe" and "--build" in cmd:
        return "cmake --build"
    if name == "cmake.exe" and " -p " in f" {cmd} ":
        return "cmake script"
    if name == "cmake.exe":
        return "cmake configure"
    if name in ("msmpeng.exe", "mpdefendercoreservice.exe", "searchindexer.exe", "searchprotocolhost.exe"):
        return "background: " + name
    return name


# ----------------------------------------------------------------------------------------------------------------------
# Machine


def this_machine_cpu_sets() -> dict | None:
    """Logical and performance CPUs of the machine running this script (GetSystemCpuSetInformation), the same way
    cold-e2e.ps1 records them at capture time: a CPU of the highest efficiency class is a performance core (on a hybrid
    Intel CPU EfficiencyClass is 1 for P-cores, 0 for E-cores; on a CPU with one class every CPU counts)."""
    if os.name != "nt":
        return None
    import ctypes
    from ctypes import wintypes
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    function = kernel32.GetSystemCpuSetInformation
    function.argtypes = [ctypes.c_void_p, wintypes.ULONG, ctypes.POINTER(wintypes.ULONG), wintypes.HANDLE, wintypes.ULONG]
    function.restype = wintypes.BOOL
    length = wintypes.ULONG(0)
    function(None, 0, ctypes.byref(length), None, 0)
    if not length.value:
        return None
    buffer = ctypes.create_string_buffer(length.value)
    if not function(buffer, length, ctypes.byref(length), None, 0):
        return None
    raw, offset, classes = buffer.raw[:length.value], 0, {}
    while offset + 20 <= len(raw):
        size = int.from_bytes(raw[offset:offset + 4], "little")
        kind = int.from_bytes(raw[offset + 4:offset + 8], "little")
        if size <= 0:
            break
        if kind == 0:  # CpuSetInformation
            group = int.from_bytes(raw[offset + 12:offset + 14], "little")
            classes[group * 64 + raw[offset + 14]] = raw[offset + 18]
        offset += size
    if not classes:
        return None
    top = max(classes.values())
    return {"logicalCpus": sorted(classes), "performanceCpus": sorted(c for c, k in classes.items() if k == top)}


def this_machine_cpu_name() -> str:
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, r"HARDWARE\DESCRIPTION\System\CentralProcessor\0") as key:
            return str(winreg.QueryValueEx(key, "ProcessorNameString")[0]).strip()
    except OSError:
        return ""


def cpu_sets(meta: dict, seen: set[int], notes: list[str]) -> tuple[list[int], list[int] | None, str]:
    """(logical CPUs, performance CPUs or None when unknown, where they came from). Runs recorded before cold-e2e.ps1
    wrote the sets fall back to this machine's, when it is evidently the same machine, and say so."""
    machine = meta.get("machine") or {}
    logical = machine.get("logicalCpus") or meta.get("logicalCpus")
    performance = machine.get("performanceCpus") or meta.get("performanceCpus")
    if logical and performance is not None:
        return sorted(logical), sorted(performance), "meta.json (recorded at capture)"
    here = this_machine_cpu_sets()
    same = here and machine.get("cpu") and machine.get("cpu") == this_machine_cpu_name() \
        and machine.get("logical") == len(here["logicalCpus"])
    if same:
        notes.append("meta.json has no logical/performance CPU sets (cold-e2e.ps1 records them only since this change); "
                     f"they are taken from this machine, which has the run's CPU ({machine.get('cpu')}) and logical CPU "
                     f"count ({machine.get('logical')}).")
        return here["logicalCpus"], here["performanceCpus"], "this machine (same CPU model and count; not recorded at capture)"
    notes.append("meta.json has no logical/performance CPU sets and this is not evidently the machine that ran the build: "
                 "no P-core/E-core split is reported.")
    count = machine.get("logical") or 0
    return sorted(set(range(count)) | seen) if count else sorted(seen), None, "unknown"


def meta_notes(run: Path, meta: dict) -> list[str]:
    """What a run's meta.json lacks or got wrong, for runs recorded before cold-e2e.ps1 wrote it."""
    notes = []
    if "mode" not in meta:
        notes.append("meta.json does not record the run mode (fresh clone or in place), the requested ref or the clone "
                     f"folder (recorded since this change); the checkout root was {meta.get('root', 'not recorded')}.")
    if meta.get("mode") == "fresh-clone":
        if "cloneReused" not in meta:
            notes.append("meta.json does not record whether the clone was new or an earlier one reset in place (recorded "
                         "since this change); before it, cold-e2e.ps1 reused an existing clone, whose unchanged files kept "
                         "their earlier on-disk, file-cache and Defender state.")
        elif meta["cloneReused"]:
            notes.append(f"The clone in {meta.get('cloneDir')} was reused (-ReuseClone: fetched, reset and cleaned), not "
                         "made anew: files unchanged since its earlier runs kept their on-disk, file-cache and Defender "
                         "state, so the checkout was not as cold as a first-time user's.")
        else:
            notes.append(f"The clone in {meta.get('cloneDir')} was made anew for this run (any earlier one was deleted).")
    if "path" not in meta:
        notes.append("meta.json does not record PATH (recorded since this change): which cmake, ninja and DLLs the build "
                     "found by name is unknown.")
    elif meta.get("pathRemoved"):
        notes.append("PATH entries inside another Exosuit or Haxeon checkout were removed before the build: "
                     + "; ".join(meta["pathRemoved"]) + ".")
    quiet = meta.get("quietWait")
    if isinstance(quiet, dict) and not quiet.get("reached", True):
        notes.append(f"The machine did not become quiet before the build: total CPU stayed above "
                     f"{quiet.get('thresholdPercent')}% for {quiet.get('waitedSeconds')} s (last "
                     f"{quiet.get('lastPercent')}%); the build started anyway.")
    if "inheritedEnvironment" not in meta:
        notes.append("meta.json does not record which HAXEON_*/EXOSUIT_* variables the runner inherited or cleared "
                     "(recorded since this change); only the cache variables cold-e2e.ps1 set are listed.")
    store = (meta.get("environment") or {}).get("HAXEON_DIGEST_STORE", "")
    if store and (run / store.replace("<run>", "").lstrip("\\/")).is_dir():
        notes.append("HAXEON_DIGEST_STORE named a folder in this run, but haxeon's DigestStore saves to that path as a "
                     "file: no content digests were kept. A single cold build does not read them back, so its times are "
                     "unaffected; a second build in the same run would be.")
    return notes


# ----------------------------------------------------------------------------------------------------------------------
# Analysis


def analyze(run: Path, xperf: Path) -> dict:
    meta = json.loads((run / "meta.json").read_text(encoding="utf-8-sig")) if (run / "meta.json").exists() else {}
    notes = meta_notes(run, meta)
    log = read_build_log(run)
    edges = read_ninja_logs(run)
    dump = dump_etl(run, xperf)
    if dump is None:
        raise SystemExit("no kernel trace (trace.etl) in the run folder; this analysis needs it")
    etw = read_etw(dump)
    processes = etw.processes

    # The build's root: stamped-build's child pwsh running build-windows.ps1.
    roots = [k for k, p in processes.items() if "build-windows.ps1" in (p.get("cmd") or "") and p["start"] is not None]
    if not roots:
        raise SystemExit("the kernel trace holds no build-windows.ps1 process")
    root = min(roots, key=lambda k: processes[k]["start"])
    children = defaultdict(list)
    by_pid = defaultdict(list)
    for key, process in processes.items():
        by_pid[process["pid"]].append(key)
    for key, process in processes.items():
        if process["start"] is None:
            continue
        # The parent is the process with that pid alive when this one started (pids are reused).
        parent = next((k for k in by_pid.get(process["ppid"], []) if processes[k]["start"] is not None
                       and processes[k]["start"] <= process["start"]
                       and (processes[k]["end"] is None or processes[k]["end"] >= process["start"])), None) \
            if process["ppid"] >= 0 else None
        process["parent"] = parent
        if parent is not None:
            children[parent].append(key)

    # Everything under the root is the build.
    build = set()
    stack = [root]
    while stack:
        key = stack.pop()
        build.add(key)
        stack.extend(children.get(key, []))
    t0 = processes[root]["start"]
    t_end = processes[root]["end"] or etw.last

    # Alignment of the build log (unix ms) to the trace (us): the root starts right after stamped-build's "#start".
    log_start = next((t for t, text in log if text == "#start"), None)
    # The trace's own start (UTC, 100 ns) puts trace time 0 at an exact wall-clock time; the build log's lines are
    # in unix ms, so both share one clock. Fall back to stamped-build's "#start" when tracestats is missing.
    trace_start_unix_ms = trace_start_unix(run)
    unix_at_t0 = (trace_start_unix_ms + t0 / 1000) if trace_start_unix_ms is not None else log_start

    # Stages: a process takes its own stage, else its parent's.
    def stages_of(key):
        found = []
        while key is not None:
            stage = classify(processes[key])
            if stage:
                found.append(stage)
            key = processes[key].get("parent")
        if not found:
            return "build-windows.ps1", "build-windows.ps1"
        return found[-1], found[0]

    # Processes that outlive their work (Visual Studio's PDB server and telemetry, a resident compiler worker) would hold
    # a stage open: they are kept, marked detached, and left out of stage spans and the critical path. A resident worker
    # is detached even when its idle timeout ends it before the build does.
    root_end = processes[root]["end"] or etw.last

    def detached(process):
        return (process["name"].lower() in DETACHED or kind_of(process) in DETACHED_KINDS
                or process["end"] is None or process["end"] > root_end)

    threads_of = defaultdict(list)
    for (pkey, tid) in set(etw.thread_cpu) | set(etw.thread_wait) | set(etw.thread_ready):
        threads_of[pkey].append(tid)

    def main_thread(key):
        tids = threads_of.get(key, [])
        if not tids:
            return None
        tid = max(tids, key=lambda t: (etw.thread_cpu.get((key, t), 0), sum(etw.thread_wait.get((key, t), {}).values())))
        waits = etw.thread_wait.get((key, tid), Counter())
        return {"tid": tid, "cpu_ms": etw.thread_cpu.get((key, tid), 0),
                "ready_ms": round(etw.thread_ready.get((key, tid), 0) / 1000, 1),
                "waits_ms": {reason: round(us / 1000, 1) for reason, us in waits.most_common()}}

    logical_cpus, performance_list, performance_source = cpu_sets(meta, {c for c in etw.cpus if c >= 0}, notes)
    performance = set(performance_list or [])
    core_rows = defaultdict(Counter)
    for (pkey, cpu), samples in etw.cpu_by_core.items():
        core_rows[pkey]["p" if cpu in performance else "e"] += samples
    thread_cores = defaultdict(Counter)
    for (pkey, tid, cpu), samples in etw.thread_by_core.items():
        thread_cores[(pkey, tid)]["p" if cpu in performance else "e"] += samples

    # CPU inside the build's window (the root's start to its end, to the 100 ms bucket): a detached process's CPU after
    # the build ended is not the build's.
    lo, hi = t0 // BUCKET_US, t_end // BUCKET_US
    cpu_in_build = Counter()
    for (pkey, bucket), samples in etw.cpu_by_bucket.items():
        if lo <= bucket <= hi:
            cpu_in_build[pkey] += samples

    rows = []
    for key in build:
        p = processes[key]
        end = p["end"] if p["end"] is not None else t_end
        waits = etw.wait_us.get(key, Counter())
        rows.append({
            "key": f"{key[0]}@{key[1]}", "pid": p["pid"], "name": p["name"], "cmd": p.get("cmd", ""),
            "start_ms": (p["start"] - t0) / 1000, "end_ms": (end - t0) / 1000, "wall_ms": (end - p["start"]) / 1000,
            "wall_in_build_ms": (min(end, t_end) - p["start"]) / 1000, "cpu_in_build_ms": cpu_in_build.get(key, 0),
            "cpu_ms": etw.cpu_samples.get(key, 0), "stage": stages_of(key)[0], "step": stages_of(key)[1],
            "detached": detached(p), "kind": kind_of(p),
            "parent": f"{p['parent'][0]}@{p['parent'][1]}" if p.get("parent") else None,
            "waits_ms": {reason: round(us / 1000, 1) for reason, us in waits.most_common()},
            "ready_ms": round(etw.ready_us.get(key, 0) / 1000, 1),
            "readied_by": dict(etw.readied_by.get(key, Counter()).most_common(5)),
            "disk": dict(etw.disk.get(key, Counter())), "file_io": dict(etw.file_io.get(key, Counter())),
            "top_files": etw.file_names.get(key, Counter()).most_common(8),
            "hard_faults": etw.hard_faults.get(key, 0), "exit": p.get("exit"),
            "threads": len(threads_of.get(key, [])), "main_thread": main_thread(key),
            "p_core_ms": core_rows.get(key, Counter())["p"] if performance_list is not None else None,
            "e_core_ms": core_rows.get(key, Counter())["e"] if performance_list is not None else None,
        })
        main = rows[-1]["main_thread"]
        if main:
            split = thread_cores.get((key, main["tid"]), Counter())
            main["p_core_ms"], main["e_core_ms"] = (split["p"], split["e"]) if performance_list is not None else (None, None)
    rows.sort(key=lambda r: r["start_ms"])
    by_key = {r["key"]: r for r in rows}

    # Stage spans and CPU. CPU is what each process used inside the build's window.
    stages = {}
    steps = {}
    for r in rows:
        for table, name in ((stages, r["stage"]), (steps, (r["stage"], r["step"]))):
            s = table.setdefault(name, {"start_ms": r["start_ms"], "end_ms": r["start_ms"], "cpu_ms": 0, "processes": 0, "detached": 0, "kinds": Counter()})
            s["start_ms"] = min(s["start_ms"], r["start_ms"])
            if not r["detached"]:
                s["end_ms"] = max(s["end_ms"], r["end_ms"])
            else:
                s["detached"] += 1
            s["cpu_ms"] += r["cpu_in_build_ms"]
            s["processes"] += 1
            s["kinds"][r["kind"]] += r["cpu_in_build_ms"]
    steps = {f"{stage} / {step}": value for (stage, step), value in steps.items() if stage != step}

    def cpu_between(keys, start_ms, end_ms):
        """CPU of these processes from start_ms to end_ms (build-relative), in 100 ms buckets: from the first bucket that
        starts after start_ms (the one holding start_ms belongs to the work before) to the one holding end_ms."""
        first, last = (t0 + int(start_ms * 1000)) // BUCKET_US + 1, (t0 + int(end_ms * 1000)) // BUCKET_US
        return sum(etw.cpu_by_bucket.get((k, b), 0) for k in keys for b in range(first, last + 1))

    # Exit waits: a stage's top process (the outermost one of that stage, e.g. build.py for the app builds) that ends
    # well after the last of the stage's other (not detached) processes, using next to no CPU meanwhile, was waiting to
    # exit: in a default build before haxeon 2d1235c12, build.py read its CLIs' output until the resident compiler
    # workers, which had inherited the pipe, ended on their idle timeout. The stage ends at its last other process; the
    # wait is a row of its own, with the detached processes that ended during it.
    exit_waits = {}
    root_stage = by_key[f"{root[0]}@{root[1]}"]["stage"]
    for name in list(stages):
        if name == root_stage:
            continue
        members = [r for r in rows if r["stage"] == name]
        top = [r for r in members if not r["parent"] or by_key.get(r["parent"], {}).get("stage") != name]
        others = [r for r in members if r not in top and not r["detached"] and r["name"].lower() != "conhost.exe"]
        if len(top) != 1 or top[0]["detached"] or not others:
            continue
        top = top[0]
        work_end = max(r["end_ms"] for r in others)
        tail = top["end_ms"] - work_end
        if tail < EXIT_WAIT_MIN_MS:
            continue
        top_key = next(k for k in build if f"{k[0]}@{k[1]}" == top["key"])
        top_cpu = cpu_between([top_key], work_end, top["end_ms"])
        if top_cpu > tail * EXIT_WAIT_MAX_CPU_SHARE:
            continue
        member_keys = [k for k in build if by_key[f"{k[0]}@{k[1]}"]["stage"] == name]
        # The stage's CPU stops where the stage now ends; what its processes used during the wait goes to the wait.
        wait_cpu = 0
        for k in member_keys:
            used = cpu_between([k], work_end, top["end_ms"])
            if used:
                wait_cpu += used
                stages[name]["cpu_ms"] -= used
                stages[name]["kinds"][by_key[f"{k[0]}@{k[1]}"]["kind"]] -= used
        ended = sorted((r for r in members if r["detached"] and r["start_ms"] < work_end and work_end <= r["end_ms"] <= top["end_ms"] + 1),
                       key=lambda r: r["end_ms"])
        wait = {
            "start_ms": work_end, "end_ms": top["end_ms"], "wall_ms": tail, "cpu_ms": wait_cpu,
            "processes": 0, "detached": 0, "kinds": {}, "exit_wait": True, "stage": name,
            "process": top["key"], "process_name": top["name"], "process_cpu_ms": top_cpu,
            "last_process_end_ms": work_end,
            "last_process": max(others, key=lambda r: r["end_ms"])["name"],
            "ended_during": [{"name": r["name"], "kind": r["kind"], "step": r["step"], "end_ms": r["end_ms"]} for r in ended],
        }
        stages[name]["end_ms"] = work_end
        stages[name]["exit_wait_ms"] = tail
        exit_waits[name] = wait
    for name, wait in exit_waits.items():
        stages[f"{name}: exit wait"] = wait
    for s in list(stages.values()) + list(steps.values()):
        s["wall_ms"] = s["end_ms"] - s["start_ms"]
        s["avg_cores"] = round(s["cpu_ms"] / s["wall_ms"], 2) if s["wall_ms"] > 0 else 0
        s["kinds"] = dict(s["kinds"].most_common()) if isinstance(s["kinds"], Counter) else s["kinds"]
    by_process_wait = {w["process"]: w for w in exit_waits.values()}

    # Kinds overall: CPU and wall time summed (both inside the build's window), process count.
    kinds = defaultdict(lambda: {"cpu_ms": 0, "count": 0, "wall_ms_sum": 0.0})
    for r in rows:
        k = kinds[r["kind"]]
        k["cpu_ms"] += r["cpu_in_build_ms"]
        k["count"] += 1
        k["wall_ms_sum"] += r["wall_in_build_ms"]

    # Critical path: from the root, repeatedly follow the child that ended last (what the parent waited on). Each step
    # notes how long the process went on after that child ended ("after_last_child_ms"): its own work, or a wait that
    # is not on a process; an exit wait (above) says which.
    critical = []
    key = root
    while True:
        r = by_key[f"{key[0]}@{key[1]}"]
        # A console host ends with the program it serves, so it is never what a parent waited on.
        kids = [k for k in children.get(key, []) if k in build and not detached(processes[k])
                and processes[k]["name"].lower() != "conhost.exe"]
        step = {"process": r["name"], "cmd": r["cmd"][:200], "start_ms": r["start_ms"], "end_ms": r["end_ms"],
                "wall_ms": r["wall_ms"], "cpu_ms": r["cpu_in_build_ms"], "waits_ms": r["waits_ms"], "main": r["main_thread"],
                "leaf": not kids}
        if r["key"] in by_process_wait:
            step["exit_wait_ms"] = by_process_wait[r["key"]]["wall_ms"]
        if not kids:
            critical.append(step)
            break
        last = max(kids, key=lambda k: processes[k]["end"] or t_end)
        step["next_child"] = by_key[f"{last[0]}@{last[1]}"]["name"]
        step["after_last_child_ms"] = r["end_ms"] - by_key[f"{last[0]}@{last[1]}"]["end_ms"]
        critical.append(step)
        key = last

    # Serial chain of the whole build: at each moment, the processes alive; sum the stretches where only one
    # build process does CPU work.
    buckets = sorted(etw.busy)
    lo, hi = t0 // BUCKET_US, t_end // BUCKET_US
    cores = max(len(etw.cpus), 1)
    timeline = []
    for b in range(lo, hi + 1):
        per_cpu = etw.busy.get(b, {})
        busy = sum(per_cpu.values()) / (BUCKET_US / 1000)  # samples are 1 ms: busy cores averaged over the bucket
        timeline.append({"t_ms": (b * BUCKET_US - t0) / 1000, "busy_cores": round(busy, 2)})
    busy_values = [x["busy_cores"] for x in timeline]
    cpu_ids = sorted(c for c in etw.cpus if c >= 0)
    per_core = {str(c): [round(etw.busy.get(b, {}).get(c, 0) / (BUCKET_US / 1000), 2) for b in range(lo, hi + 1)] for c in cpu_ids}
    kind_of_key = {key: kind_of(processes[key]) for key in build}
    background = {"msmpeng.exe": "Defender", "mpdefendercoreservice.exe": "Defender", "searchindexer.exe": "indexers",
                  "searchprotocolhost.exe": "indexers", "searchfilterhost.exe": "indexers", "everything.exe": "indexers"}
    by_kind_bucket = defaultdict(Counter)
    for (pkey, bucket), samples in etw.cpu_by_bucket.items():
        if not lo <= bucket <= hi:
            continue
        if pkey in kind_of_key:
            group = kind_of_key[pkey]
        else:
            group = background.get(processes[pkey]["name"].lower(), "other programs")
        by_kind_bucket[group][bucket - lo] += samples
    cpu_by_kind = {group: [round(counts.get(i, 0) / (BUCKET_US / 1000), 2) for i in range(hi - lo + 1)]
                   for group, counts in by_kind_bucket.items()}
    wall_ms = (t_end - t0) / 1000
    total_cpu_ms = sum(r["cpu_in_build_ms"] for r in rows)
    utilization = {
        "cores": cores, "wall_ms": wall_ms, "build_cpu_ms": total_cpu_ms,
        "avg_busy_cores_all": round(sum(busy_values) / len(busy_values), 2) if busy_values else 0,
        "avg_build_cores": round(total_cpu_ms / wall_ms, 2) if wall_ms else 0,
        "ms_with_le_1_core": sum(100 for v in busy_values if v <= 1.25),
        "ms_with_le_2_cores": sum(100 for v in busy_values if v <= 2.25),
        "ms_with_ge_half": sum(100 for v in busy_values if v >= cores / 2),
    }
    # Non-build CPU in the build's window (Defender, indexer, the user's own programs).
    outside = Counter()
    for (key, bucket), samples in etw.cpu_by_bucket.items():
        if key not in build and lo <= bucket <= hi:
            outside[processes[key]["name"]] += samples
    # A busy machine: other programs' CPU during the build, against the build's own. Defender is named: it scans the
    # files the build writes, so it is the usual one.
    outside_ms = sum(outside.values())
    defender_ms = sum(v for k, v in outside.items() if k.lower() in ("msmpeng.exe", "mpdefendercoreservice.exe"))
    if total_cpu_ms and outside_ms > NOISY_OUTSIDE_SHARE * total_cpu_ms:
        top = ", ".join(f"{name} {ms / 1000:.1f} s" for name, ms in outside.most_common(5))
        notes.append(f"Noisy run: programs outside the build used {outside_ms / 1000:.1f} s of CPU during it "
                     f"({outside_ms / total_cpu_ms * 100:.0f}% of the build's {total_cpu_ms / 1000:.1f} s; Defender "
                     f"{defender_ms / 1000:.1f} s). Busiest: {top}. Its times are slower than a quiet machine's.")
    # ninja edges aligned: each tree's run starts with the ninja.exe whose parent cmake --build names the tree.
    ninja_procs = [r for r in rows if r["name"].lower() == "ninja.exe"]
    aligned = []
    for tree in sorted({e["tree"] for e in edges}):
        tree_runs = sorted({e["run"] for e in edges if e["tree"] == tree})
        candidates = []
        for n in ninja_procs:
            parent = by_key.get(n["parent"]) if n["parent"] else None
            hay = ((parent or {}).get("cmd", "") + " " + n["cmd"]).replace("\\", "/").lower()
            # Only a build's ninja writes this log; a configure also runs ninja, for its try_compile checks.
            if "--build" not in (parent or {}).get("cmd", ""):
                continue
            if tree.lower() in hay or ("--preset" in hay and "windows-msvc" in tree.lower()):
                candidates.append(n)
        candidates.sort(key=lambda n: n["start_ms"])
        for index, run_index in enumerate(tree_runs):
            base = candidates[index]["start_ms"] if index < len(candidates) else None
            for e in edges:
                if e["tree"] == tree and e["run"] == run_index:
                    aligned.append({**e, "abs_start_ms": None if base is None else base + e["start"],
                                    "abs_end_ms": None if base is None else base + e["end"]})

    # The headline numbers, each from the process tree: the bootstrap, the app builds up to the last haxeon CLI's exit,
    # the exit wait after it, and each app's CLI.
    clis = [r for r in rows if r["kind"] == "haxeon CLI" and not r["detached"] and r["step"].startswith("app: ")]
    app_wait = exit_waits.get("app builds")
    summary = {
        "wall_ms": wall_ms,
        "bootstrap_ms": stages.get("bootstrap", {}).get("wall_ms"),
        "app_builds_start_ms": stages.get("app builds", {}).get("start_ms"),
        "app_builds_ms": stages.get("app builds", {}).get("wall_ms"),
        "last_cli_exit_ms": max((r["end_ms"] for r in clis), default=None),
        "exit_wait_ms": app_wait["wall_ms"] if app_wait else 0.0,
        "exit_wait_end_ms": app_wait["end_ms"] if app_wait else None,
        "apps": {r["step"][5:]: {"start_ms": r["start_ms"], "end_ms": r["end_ms"], "wall_ms": r["wall_ms"]}
                 for r in sorted(clis, key=lambda r: r["step"])},
        "build_cpu_ms": total_cpu_ms,
        "detached_cpu_after_build_ms": sum(r["cpu_ms"] - r["cpu_in_build_ms"] for r in rows if r["detached"]),
    }

    return {
        "meta": meta, "t0_unix_ms": unix_at_t0, "wall_ms": wall_ms, "summary": summary, "notes": notes,
        "processes": rows, "stages": stages,
        "steps": steps, "kinds": dict(sorted(kinds.items(), key=lambda kv: -kv[1]["cpu_ms"])), "critical_path": critical,
        "utilization": utilization, "timeline": timeline, "outside_build_cpu_ms": dict(outside.most_common(15)),
        "outside_build_cpu_total_ms": outside_ms, "defender_cpu_ms": defender_ms,
        "ninja_edges": aligned, "log": [((t - unix_at_t0) if unix_at_t0 else None, text) for t, text in log],
        "etw_unknown_events": dict(etw.unknown_events.most_common(20)), "cpus": cores,
        "per_core": per_core, "cpu_by_kind": cpu_by_kind, "bucket_ms": BUCKET_US / 1000,
        "logical_cpus": logical_cpus, "performance_cpus": performance_list, "performance_cpus_source": performance_source,
    }


# ----------------------------------------------------------------------------------------------------------------------
# Outputs


def perfetto(result: dict) -> dict:
    """Chrome trace JSON (Perfetto opens it): one track per process under its stage, ninja edges per tree, busy cores,
    and every build-log line as an instant on a log track."""
    events = []
    stage_pids = {}

    def stage_pid(stage):
        if stage not in stage_pids:
            stage_pids[stage] = 1000 + len(stage_pids)
            events.append({"ph": "M", "name": "process_name", "pid": stage_pids[stage], "args": {"name": stage}})
            events.append({"ph": "M", "name": "process_sort_index", "pid": stage_pids[stage], "args": {"sort_index": stage_pids[stage]}})
        return stage_pids[stage]

    # Lanes: pack processes of a stage into the fewest lanes that never overlap.
    lanes = defaultdict(list)
    for r in result["processes"]:
        pid = stage_pid(r["stage"])
        lane = next((i for i, end in enumerate(lanes[pid]) if end <= r["start_ms"]), None)
        if lane is None:
            lane = len(lanes[pid])
            lanes[pid].append(0)
        lanes[pid][lane] = r["end_ms"]
        events.append({"ph": "X", "pid": pid, "tid": lane, "ts": r["start_ms"] * 1000, "dur": max(r["wall_ms"], 0.001) * 1000,
                       "name": f"{r['kind']}: {r['name']}", "cat": r["kind"],
                       "args": {"cmd": r["cmd"][:2000], "pid": r["pid"], "cpu_ms": r["cpu_ms"], "waits_ms": r["waits_ms"],
                                "ready_ms": r["ready_ms"], "readied_by": r["readied_by"], "disk": r["disk"],
                                "file_io": r["file_io"], "hard_faults": r["hard_faults"], "exit": r["exit"]}})
    for name, s in result["stages"].items():
        if s.get("exit_wait"):
            pid = stage_pid(s["stage"])
            events.append({"ph": "M", "name": "thread_name", "pid": pid, "tid": 9999, "args": {"name": "exit wait"}})
            events.append({"ph": "X", "pid": pid, "tid": 9999, "ts": s["start_ms"] * 1000, "dur": s["wall_ms"] * 1000,
                           "name": f"exit wait: {s['process_name']}", "cat": "exit wait",
                           "args": {"after_last_process": s["last_process"], "ended_during": s["ended_during"]}})
    ninja_pid = 900
    events.append({"ph": "M", "name": "process_name", "pid": ninja_pid, "args": {"name": "ninja edges (from .ninja_log)"}})
    tree_tids = {}
    for e in result["ninja_edges"]:
        if e["abs_start_ms"] is None:
            continue
        tid = tree_tids.setdefault(e["tree"], len(tree_tids))
        events.append({"ph": "X", "pid": ninja_pid, "tid": tid, "ts": e["abs_start_ms"] * 1000,
                       "dur": max(e["end"] - e["start"], 0.001) * 1000, "name": Path(e["output"]).name,
                       "args": {"output": e["output"], "tree": e["tree"]}})
    for tree, tid in tree_tids.items():
        events.append({"ph": "M", "name": "thread_name", "pid": ninja_pid, "tid": tid, "args": {"name": tree}})
    counter_pid = 800
    events.append({"ph": "M", "name": "process_name", "pid": counter_pid, "args": {"name": f"CPU ({result['cpus']} logical)"}})
    for point in result["timeline"]:
        events.append({"ph": "C", "pid": counter_pid, "name": "busy cores (all processes)", "ts": point["t_ms"] * 1000,
                       "args": {"busy": point["busy_cores"]}})
    log_pid = 700
    events.append({"ph": "M", "name": "process_name", "pid": log_pid, "args": {"name": "build output"}})
    for t, text in result["log"]:
        if t is None:
            continue
        events.append({"ph": "i", "s": "t", "pid": log_pid, "tid": 0, "ts": t * 1000, "name": text[:160]})
    return {"traceEvents": events, "displayTimeUnit": "ms"}


def thread_split(main: dict | None) -> str:
    """The busiest thread's time: on CPU, waiting for a CPU, and blocked by reason."""
    if not main:
        return ""
    waits = ", ".join(f"{k} {v:.0f}" for k, v in list(main["waits_ms"].items())[:3] if v >= 1)
    return f"run {main['cpu_ms']}, ready {main['ready_ms']:.0f}" + (f"; blocked: {waits}" if waits else "")


def report(result: dict) -> str:
    u = result["utilization"]
    lines = [f"# Cold end-to-end build: {result['meta'].get('name', '')}", ""]
    m = result["meta"]
    lines += [f"- exosuit `{str(m.get('exosuitCommit', ''))[:10]}`, haxeon `{str(m.get('haxeonCommit', ''))[:10]}`, self-hosted: {m.get('selfHosted')}",
              f"- machine: {m.get('machine', {}).get('cpu')} ({u['cores']} logical CPUs in the trace), Defender: {m.get('defender')}",
              f"- performance cores: {len(result['performance_cpus']) if result['performance_cpus'] is not None else 'unknown'} of "
              f"{len(result['logical_cpus'])} logical CPUs, from {result['performance_cpus_source']}",
              f"- mode: {m.get('mode', 'not recorded')}"
              + (f" ({'reused clone' if m['cloneReused'] else 'new clone'})" if m.get('cloneReused') is not None else "")
              + f", ref: {m.get('ref') or 'not recorded'}, checkout: {m.get('root', 'not recorded')}",
              f"- CPU outside the build during it: {result.get('outside_build_cpu_total_ms', 0) / 1000:.1f} s, of it Defender "
              f"{result.get('defender_cpu_ms', 0) / 1000:.1f} s",
              f"- exit code: {m.get('exitCode')}", "",
              f"**Wall clock: {u['wall_ms'] / 1000:.1f} s.** Build CPU {u['build_cpu_ms'] / 1000:.1f} s = "
              f"{u['avg_build_cores']} cores on average out of {u['cores']}. "
              f"{u['ms_with_le_1_core'] / 1000:.1f} s with at most one core busy, {u['ms_with_le_2_cores'] / 1000:.1f} s with at most two, "
              f"{u['ms_with_ge_half'] / 1000:.1f} s with half the machine or more. "
              "CPU counts every build process inside the build's window, detached ones included.", ""]
    sm = result.get("summary") or {}
    if sm:
        fmt = lambda ms: "n/a" if ms is None else f"{ms / 1000:.1f} s"
        lines += ["| | |", "|---|---:|", f"| Wall clock (build-windows.ps1) | {fmt(sm['wall_ms'])} |",
                  f"| Bootstrap | {fmt(sm['bootstrap_ms'])} |",
                  f"| App builds (stage wall, exit wait excluded) | {fmt(sm['app_builds_ms'])} |",
                  f"| Last haxeon CLI exit | at {fmt(sm['last_cli_exit_ms'])} |",
                  f"| Exit wait (build.py after its last child) | {fmt(sm['exit_wait_ms'])} |"]
        lines += [f"| App: {app} (its haxeon CLI) | {fmt(a['wall_ms'])} ({a['start_ms'] / 1000:.1f}–{a['end_ms'] / 1000:.1f} s) |" for app, a in sm["apps"].items()]
        lines += [""]
    if result.get("notes"):
        lines += ["## Notes on this run's records", ""] + [f"- {n}" for n in result["notes"]] + [""]
    lines += ["## Stages", "", "A stage ends when its last process (other than detached helpers such as the resident compiler worker) ends. "
              "An exit wait is the time a stage's top process went on after that, using next to no CPU.", "",
              "| stage | start s | wall s | CPU s | avg cores | processes | CPU by kind |", "|---|---:|---:|---:|---:|---:|---|"]
    for name, s in sorted(result["stages"].items(), key=lambda kv: kv[1]["start_ms"]):
        if s.get("exit_wait"):
            held = ", ".join(f"{d['kind']} ({d['step']}) at {d['end_ms'] / 1000:.1f} s" for d in s["ended_during"]) or "none"
            lines.append(f"| {name} | {s['start_ms'] / 1000:.1f} | {s['wall_ms'] / 1000:.1f} | {s['cpu_ms'] / 1000:.1f} | {s['avg_cores']} | – | "
                         f"{s['process_name']} waited ({s['process_cpu_ms'] / 1000:.1f} s CPU) after its last child, {s['last_process']}, exited; "
                         f"detached processes that ended meanwhile: {held} |")
            continue
        kinds = ", ".join(f"{k} {v / 1000:.1f}" for k, v in list(s["kinds"].items())[:4])
        lines.append(f"| {name} | {s['start_ms'] / 1000:.1f} | {s['wall_ms'] / 1000:.1f} | {s['cpu_ms'] / 1000:.1f} | {s['avg_cores']} | {s['processes']} | {kinds} |")
    if result.get("steps"):
        lines += ["", "## Steps inside stages", "", "| step | start s | wall s | CPU s | avg cores | processes | CPU by kind |", "|---|---:|---:|---:|---:|---:|---|"]
        for name, s in sorted(result["steps"].items(), key=lambda kv: kv[1]["start_ms"]):
            kinds = ", ".join(f"{k} {v / 1000:.1f}" for k, v in list(s["kinds"].items())[:4])
            lines.append(f"| {name} | {s['start_ms'] / 1000:.1f} | {s['wall_ms'] / 1000:.1f} | {s['cpu_ms'] / 1000:.1f} | {s['avg_cores']} | {s['processes']} | {kinds} |")
    lines += ["", "## Critical path", "", "Each step is the process its parent waited on last. \"After its child\" is how long the "
              "process went on after that child ended (its own work, or an exit wait where marked).", "",
              "| process | start s | wall s | after its child s | CPU s | busiest thread (ms) |", "|---|---:|---:|---:|---:|---|"]
    for step in result["critical_path"]:
        after = "" if step.get("leaf") else f"{step.get('after_last_child_ms', 0) / 1000:.1f}" + (" (exit wait)" if step.get("exit_wait_ms") else "")
        lines.append(f"| {step['process']} `{step['cmd'][:90]}` | {step['start_ms'] / 1000:.1f} | {step['wall_ms'] / 1000:.1f} | {after} | {step['cpu_ms'] / 1000:.1f} | {thread_split(step.get('main'))} |")
    lines += ["", "## Where the CPU went, by kind of process", "", "| kind | processes | CPU s | summed wall s |", "|---|---:|---:|---:|"]
    for name, k in list(result["kinds"].items())[:25]:
        lines.append(f"| {name} | {k['count']} | {k['cpu_ms'] / 1000:.1f} | {k['wall_ms_sum'] / 1000:.1f} |")
    lines += ["", "## Longest processes", "", "CPU is all threads; the busiest thread's split shows what the process waited on.", "",
              "| process | stage | wall s | CPU s | CPU/wall | threads | busiest thread (ms) | readied by | disk |", "|---|---|---:|---:|---:|---:|---|---|---|"]
    for r in sorted(result["processes"], key=lambda r: -r["wall_ms"])[:30]:
        ratio = r["cpu_ms"] / r["wall_ms"] if r["wall_ms"] else 0
        waits = f"{r['threads']} | {thread_split(r.get('main_thread'))}"
        readied = ", ".join(f"{k} {v}" for k, v in list(r["readied_by"].items())[:3])
        disk = f"r {r['disk'].get('readBytes', 0) // 1024} KB, w {r['disk'].get('writeBytes', 0) // 1024} KB" if r["disk"] else ""
        lines.append(f"| {r['name']} `{r['cmd'][:80]}` | {r['stage']} | {r['wall_ms'] / 1000:.1f} | {r['cpu_ms'] / 1000:.1f} | {ratio:.2f} | {waits} | {readied} | {disk} |")
    lines += ["", "## CPU outside the build during it", "", "| process | CPU s |", "|---|---:|"]
    for name, ms in result["outside_build_cpu_ms"].items():
        lines.append(f"| {name} | {ms / 1000:.1f} |")
    lines += ["", f"Unparsed trace events: {result['etw_unknown_events']}", ""]
    return "\n".join(lines)


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    run = Path(sys.argv[1]).resolve()
    xperf = Path(sys.argv[sys.argv.index("--xperf") + 1]) if "--xperf" in sys.argv else XPERF
    result = analyze(run, xperf)
    (run / "report.json").write_text(json.dumps(result, indent=1, default=str), encoding="utf-8")
    (run / "trace.json").write_text(json.dumps(perfetto(result)), encoding="utf-8")
    (run / "report.md").write_text(report(result), encoding="utf-8")
    for note in result["notes"]:
        print(f"note: {note}")
    print(f"wrote {run / 'report.md'}, {run / 'trace.json'} (open in https://ui.perfetto.dev), {run / 'report.json'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
