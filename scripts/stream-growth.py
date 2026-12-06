"""Window GC heap growth while terminals stream: one isolated Exosuit, N terminals running a deterministic streamer,
the window's GC heap sampled (after a full collection) every --every seconds, a live-heap census (`heapCensus`, to
window.log) after --warmup and at the end, and the window's allocation sites over a quiet idle interval first.

usage: stream-growth.py --out DIR [--terminals 4] [--minutes 12] [--rate 20] [--streamer PATH]"""
from __future__ import annotations
import argparse, importlib.util, json, re, subprocess, sys, tempfile, time, shutil
from pathlib import Path
_spec = importlib.util.spec_from_file_location("memory_workload", Path(__file__).with_name("memory-workload.py"))
MW = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(MW)
MS = MW.MS
ROOT = MS.ROOT


def heap(env: dict, label: str | None = None) -> dict:
    params = {"collect": True}
    if label:
        params["heapCensus"] = label
    s = MS.call(env, "exosuit.memory", params, timeout=180)
    return {"heap_mb": round(s["heapBytes"] / 2**20, 2), "allocated_mb": round(s["allocatedBytes"] / 2**20, 2)}


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--terminals", type=int, default=4)
    p.add_argument("--minutes", type=float, default=12)
    p.add_argument("--rate", type=float, default=20)
    p.add_argument("--every", type=float, default=20)
    p.add_argument("--warmup", type=float, default=120)
    p.add_argument("--idle", type=float, default=30)
    p.add_argument("--streamer", default=str(Path(__file__).with_name("stream-output.py")))
    p.add_argument("--gui-lock-minutes", type=float, default=7,
                   help="wait up to this long for the machine-wide GUI lock before the window appears (0: do not take it)")
    o = p.parse_args()
    run = o.out
    run.mkdir(parents=True, exist_ok=True)
    state = Path(tempfile.mkdtemp(prefix="exg")) / "w"
    state.mkdir(mode=0o700, parents=True)
    env = MW.environment(run, state)
    result: dict = {"options": {k: str(v) for k, v in vars(o).items()}, "series": []}
    log = open(run / "window.log", "w")
    with MW.GuiLock(o.gui_lock_minutes):
        launcher = subprocess.Popen([sys.executable, str(ROOT / "scripts" / "run.py"), str(ROOT)], env=env, cwd=ROOT,
                                    stdout=log, stderr=subprocess.STDOUT, creationflags=subprocess.CREATE_NEW_PROCESS_GROUP)
        try:
            window = MS.wait("the window process", lambda: next((pid for pid, command in MS.children(launcher.pid)
                                                                 if MS.mentions(command, MS.WINDOW)), None), 300, 0.1)
            result["window_parked"] = bool(MS.wait("the window to park", lambda: MS.park_window(window), 60, 0.05))
        except BaseException:
            MS.kill_tree(launcher.pid)
            shutil.rmtree(state.parent, ignore_errors=True)
            raise
    try:
        MS.wait("the window", lambda: f"pid {window} " in MS.ctl(env, "list", timeout=10), 180, 1.0)
        time.sleep(20)
        result["idle"] = MW.idle_rate(env, o.idle, run / "census-idle.json")
        result["idle_heap"] = heap(env)
        terminals = []
        for _ in range(o.terminals):
            created = MS.call(env, "exosuit.terminal.create")
            terminal = created.get("id") or created.get("result", {}).get("id")
            terminals.append(terminal)
            MS.wait("the terminal's prompt", lambda: any(r.strip() for r in MS.call(env, "exosuit.terminal.read", {"id": terminal})["rows"]), 60)
            MS.call(env, "exosuit.terminal.send", {"id": terminal, "text": f"python \"{o.streamer}\" {o.rate}\r"})
        start = time.time()
        census_done = False
        work_census = 0  # 0: not started, 1: recording, 2: dumped
        while time.time() - start < o.minutes * 60:
            t = round(time.time() - start, 1)
            label = None
            if not census_done and t >= o.warmup:
                label, census_done = "warm", True
                result["regions_warm"] = MS.REGIONS.groups(MS.REGIONS.breakdown(window))
            if work_census == 0 and t >= o.warmup + 30:
                MS.call(env, "exosuit.memory", {"census": "start"})
                work_census, work_from = 1, t
            elif work_census == 1 and t >= work_from + 60:
                MS.call(env, "exosuit.memory", {"census": "dump", "path": str(run / "census-work.json")}, timeout=120)
                work_census = 2
            h = heap(env, label)
            h["t"] = t
            h["private_mb"] = round(MS.measure_process(window).get("private_mb", 0), 1)
            result["series"].append(h)
            print(json.dumps(h), flush=True)
            time.sleep(o.every)
        end = heap(env, "end")
        result["regions_end"] = MS.REGIONS.groups(MS.REGIONS.breakdown(window))
        end["t"] = round(time.time() - start, 1)
        result["series"].append(end)
        pts = [(s["t"], s["heap_mb"]) for s in result["series"] if s["t"] >= o.warmup]
        result["heap_slope_mb_min_after_warmup"] = MW.slope(pts)
        half = [(s["t"], s["heap_mb"]) for s in result["series"] if s["t"] >= o.minutes * 30]
        result["heap_slope_mb_min_2nd_half"] = MW.slope(half)
        printed = []
        for terminal in terminals:
            rows = "\n".join(MS.call(env, "exosuit.terminal.read", {"id": terminal})["rows"])
            numbers = [int(x) for x in re.findall(r"\[(\d{7})\]", rows)]
            printed.append(max(numbers) if numbers else None)
            MS.call(env, "exosuit.terminal.send", {"id": terminal, "text": "\x03"})
        result["lines_printed"] = printed
    finally:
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
        time.sleep(2)
        for entry in MS.checkout_processes(state, launcher.pid if launcher.poll() is None else None):
            MS.kill_tree(entry["pid"])
        shutil.rmtree(state.parent, ignore_errors=True)
    print(json.dumps({k: result.get(k) for k in ("idle", "heap_slope_mb_min_after_warmup", "heap_slope_mb_min_2nd_half")}, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
