"""Live edit latency, stage by stage (run through measure.ps1 -Live -Drive live_edits).

The editor runs from `scripts/run.py --live` of the checkout under test. Once the window is up and idle, the scenario
makes a series of one-file edits to that checkout and times each one through the stages a live edit passes:

  detect   the save -> the watcher's `rebuild-started` event (graphical/build/host/live.hl.watch-events.jsonl)
  compile  `rebuild-started` -> `build-ok` (the whole rebuild; the watcher takes no other edit until it returns)
  apply    `rebuild-started` -> the live host's `patch-applied` (compile up to the stamp, the host noticing it, applying it)
  frame    `patch-applied` -> the next frame the app rendered (switch.txt, EXOSUIT_SWITCH_TRACE)
  visible  the save -> when the first window snapshot that showed the edited text was asked for (string edits only)

Kinds (LIVE_EDITS picks them, default "string,body"; LIVE_EDIT_COUNT edits of each, default 5):

  string   graphical/src/ui/ExosuitApp.hx: the toolbar's Commands button gets a new label each time ("Commands 1", ...).
  body     src/devtools/HangWatchdog.hx: the body of `phase` (called every tick) keeps a different number of phases.
  wide     haxeon/packages/ui/src/haxeon/ui/LayoutStyle.hx (imported by 64 modules): the body of `overriddenBy` changes.
  class    graphical/src/ui/StatusBarCursor.hx: the first edit adds a class the caret summary uses, the later ones change its body; restoring the file removes it (a reload).

Every edit must patch (`patch-applied`); a reload, a refused patch or a failed build is recorded as such. The compiler's
phase report lines (`driver phases`, `compiler phases`) and the host's `patch timing` line are kept per edit when the
watch prints them (EXOSUIT_LIVE_VERBOSITY=detailed for run.py). `scripts/live-status.py` must exit 0 at the end. The
window is closed and the files are restored before the scenario ends, whatever happened (their `git diff` is empty).
Results: result/results.json (checks) and result/live_edits.json (one record per edit)."""
import json
import os
import re
import subprocess
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port_common import *  # noqa: F401,F403
from gui_driver import qpc, qpc_frequency  # noqa: E402

FIXTURE = port_fixture({"workspaces": ["alpha"], "open": "alpha"})
# LIVE_VERBOSITY=diagnostic adds the IR pass costs (metering them costs time too).
FIXTURE["env"]["EXOSUIT_LIVE_VERBOSITY"] = os.environ.get("LIVE_VERBOSITY", "detailed")
FIXTURE["env"]["HAXEON_WATCH_TIMINGS"] = "1"
APP = os.path.join("graphical", "src", "ui", "ExosuitApp.hx")
WATCHDOG = os.path.join("src", "devtools", "HangWatchdog.hx")
CURSOR = os.path.join("graphical", "src", "ui", "StatusBarCursor.hx")
STYLE = os.path.join("haxeon", "packages", "ui", "src", "haxeon", "ui", "LayoutStyle.hx")
TERMINAL = ("patch-applied", "patch-rejected", "build-failed", "reload")


def events_path(root):
    return os.path.join(root, "graphical", "build", "host", "live.hl.watch-events.jsonl")


def events(root):
    try:
        with open(events_path(root), encoding="utf-8") as f:
            out = []
            for line in f:
                try:
                    out.append(json.loads(line))
                except ValueError:
                    pass
            return out
    except OSError:
        return []


def host_log(root):
    try:
        with open(os.path.join(root, "graphical", "build", "host", "live.hl.watch.log"), encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def string_edit(original, n):
    before = 'toolbarButton("Commands", IconName.Search'
    if original.count(before.encode()) != 1:
        raise Failure("%s does not hold exactly one %r" % (APP, before))
    label = "Commands %d" % n
    return original.replace(before.encode(), ('toolbarButton("%s", IconName.Search' % label).encode()), label


def body_edit(original, n):
    before = b"if (list.length >= 12) list = list.slice(list.length - 11);"
    # main 5f6b6a36 replaced that line (a ring buffer now): change `phase`'s body there instead.
    ring = b"\t\tlastPhase = name;\n\t\trecent[nextRecent] = name;"
    if original.count(before) != 1 and original.count(ring) == 1:
        return original.replace(ring, ("\t\tlastPhase = name.length == -%d ? \"\" : name;\n\t\trecent[nextRecent] = name;" % (n + 1)).encode()), None
    if original.count(before) != 1:
        raise Failure("%s does not hold exactly one %r" % (WATCHDOG, before))
    keep = 12 + n
    return original.replace(before, ("if (list.length >= %d) list = list.slice(list.length - %d);" % (keep, keep - 1)).encode()), None


def class_edit(original, n):
    before = b'"Ln " + (selection.cursor.line + 1)'
    if original.count(before) != 1:
        raise Failure("%s does not hold exactly one %r" % (CURSOR, before))
    text = original.replace(before, b'LiveAddedLabel.line() + (selection.cursor.line + 1)')
    # The first edit adds the class; the later ones change its body.
    text += ('\n\nclass LiveAddedLabel {\n\tpublic static function line():String\n\t\treturn "Line%s ";\n}\n'
             % ("" if n <= 1 else " " + str(n))).encode()
    return text, None


def wide_edit(original, n):
    before = b"\t\tif (overrides != null)\n\t\t\thaxeon.Diff.assign(result, overrides, overrides.assigned);"
    if original.count(before) != 1:
        raise Failure("%s does not hold exactly one %r" % (STYLE, before))
    after = "\t\tif (overrides != null && %d > 0)\n\t\t\thaxeon.Diff.assign(result, overrides, overrides.assigned);" % (n + 1)
    return original.replace(before, after.encode()), None


KINDS = {"string": (APP, string_edit), "body": (WATCHDOG, body_edit), "class": (CURSOR, class_edit),
         "wide": (STYLE, wide_edit)}


def first_frame_after(gui, tick):
    for t in frames(gui):
        if t > tick:
            return t
    return None


def one_edit(gui, root, kind, n, originals, records):
    path_rel, make = KINDS[kind]
    path = os.path.join(root, path_rel)
    text, label = make(originals[path_rel], n)
    begin(gui, "%s-%d" % (kind, n))
    seen = len(events(root))
    log_before = len(host_log(root))
    q0 = qpc()
    t0 = time.time() * 1000
    with open(path, "wb") as f:
        f.write(text)
    mark(gui, "edit %s %d" % (kind, n))
    terminal, visible_ms = None, None
    end_at = time.monotonic() + 40
    while terminal is None and time.monotonic() < end_at:
        new = events(root)[seen:]
        terminal = next((e for e in new if e.get("kind") in TERMINAL), None)
        if terminal is None:
            time.sleep(0.02)
    polls = []
    # Right after the patch: does the edited text show without a restart or resize (polled for 3 s)?
    if label is not None and terminal is not None and terminal.get("kind") == "patch-applied":
        until = time.monotonic() + 3
        while visible_ms is None and time.monotonic() < until:
            asked = time.time() * 1000 - t0
            try:
                shown = bool(gui.find(gui.snapshot(), label))
            except Failure:
                shown = None
            polls.append((round(asked), round(time.time() * 1000 - t0), shown))
            if shown:
                visible_ms = asked
            else:
                time.sleep(0.05)
    # The edit is isolated: the next one waits until this rebuild has returned (build-ok or build-failed).
    settle_until = time.monotonic() + 40
    while time.monotonic() < settle_until and not any(e.get("kind") in ("build-ok", "build-failed") for e in events(root)[seen:]):
        time.sleep(0.05)
    new = events(root)[seen:]
    record = {"kind": kind, "n": n, "file": path_rel, "save_ms": t0,
              "result": (terminal or {}).get("kind", "timeout"), "message": (terminal or {}).get("message")}

    def at(kind_name):
        e = next((e for e in new if e.get("kind") == kind_name), None)
        return None if e is None else e.get("time")
    started, built, published = at("rebuild-started"), at("build-ok"), at("patch-published")
    applied = at("patch-applied")
    record.update({
        "detect_ms": None if started is None else started - t0,
        "compile_ms": None if started is None or built is None else built - started,
        "apply_ms": None if started is None or applied is None else applied - started,
        "save_to_applied_ms": None if applied is None else applied - t0,
        "reload_reasons": next((e.get("reloadReasons") for e in new if e.get("kind") == "patch-published"), None),
        "phase_lines": [e.get("line") for e in new if e.get("kind") == "output-line"
                        and re.search(r"driver phases|compiler phases|frontend stages|frontend |ir passes", e.get("line") or "")],
        "rebuilds": sum(1 for e in new if e.get("kind") == "rebuild-started"),
        "build_ok_after_applied_ms": None if built is None or applied is None else built - applied,
        "marks": [(e.get("message"), e.get("time") - t0) for e in new if e.get("kind") == "timing"],
    })
    if applied is not None:
        tick = q0 + int((applied - t0) * qpc_frequency() / 1000)
        frame = None
        wait_until = time.monotonic() + 2
        while frame is None and time.monotonic() < wait_until:
            frame = first_frame_after(gui, tick)
            if frame is None:
                time.sleep(0.02)
        record["frame_ms"] = None if frame is None else round((frame - tick) * 1000 / qpc_frequency(), 1)
    if label is not None:
        record["visible_ms"] = visible_ms
        record["visible"] = visible_ms is not None
        record["visible_polls"] = polls
    log = host_log(root)[log_before:]
    timing = re.findall(r"patch timing ms: [^\r\n]*", log)
    record["host_timing"] = timing[-1] if timing else None
    records.append(record)
    print("%s %d: %s detect=%s compile=%s apply=%s frame=%s visible=%s total=%s" % (
        kind, n, record["result"], record["detect_ms"], record["compile_ms"], record["apply_ms"], record.get("frame_ms"),
        record.get("visible_ms"), record["save_to_applied_ms"]), flush=True)
    with open(os.path.join(gui.out, "live_edits.json"), "w") as f:
        json.dump(records, f, indent=1)
    time.sleep(float(os.environ.get("LIVE_EDIT_PAUSE", "1.0")))


def run(gui):
    root = checkout()
    kinds = [k for k in os.environ.get("LIVE_EDITS", "string,body").split(",") if k]
    count = int(os.environ.get("LIVE_EDIT_COUNT", "5"))
    originals = {}
    for kind in set(kinds) | {"string"}:
        rel = KINDS[kind][0]
        with open(os.path.join(root, rel), "rb") as f:
            originals[rel] = f.read()
    records = []
    try:
        attached(gui, "Alpha")
        check_traced(gui)
        gui.check("the toolbar has its Commands button", lambda s: gui.find(s, "Commands"), 10)
        time.sleep(2)
        idle(gui, "idle", 2)
        if os.environ.get("LIVE_EDIT_WARMUP", "1") == "1":
            # The first edit of a session may reload (a worker without the running module's history); it is recorded apart.
            one_edit(gui, root, "string", 0, originals, records)
            records[-1]["warmup"] = True
        for kind in kinds:
            for n in range(1, (1 if kind == "class" else count) + 1):
                one_edit(gui, root, kind, n, originals, records)
            # Restored as soon as the kind is done, so a run stopped later leaves less behind.
            rel = KINDS[kind][0]
            with open(os.path.join(root, rel), "wb") as f:
                f.write(originals[rel])
        measured = [r for r in records if not r.get("warmup")]
        applied = [r for r in measured if r["result"] == "patch-applied"]
        gui.results.append({"check": "every edit is applied as a live patch", "ok": len(applied) == len(measured),
                            "applied": len(applied), "edits": len(measured)})
        strings = [r for r in measured if r["kind"] == "string"]
        if strings:
            gui.results.append({"check": "every string edit shows without a restart or resize",
                                "ok": all(r.get("visible") for r in strings),
                                "shown": sum(1 for r in strings if r.get("visible")), "edits": len(strings)})
        end(gui)
        status = subprocess.run([sys.executable, "-I", os.path.join(root, "scripts", "live-status.py")], cwd=root,
                                capture_output=True, text=True, timeout=30, creationflags=0x08000000)
        gui.results.append({"check": "live-status.py reports the last patch applied (exit 0)", "ok": status.returncode == 0,
                            "output": (status.stdout + status.stderr)[-1500:]})
        gui._save()
        close_window(gui)
    finally:
        for rel, original in originals.items():
            with open(os.path.join(root, rel), "wb") as f:
                f.write(original)
        # Each in its own repository: LayoutStyle.hx is in the haxeon submodule.
        restored = all(subprocess.run(["git", "-C", os.path.dirname(os.path.join(root, rel)), "diff", "--quiet", "--",
                                       os.path.basename(rel)], capture_output=True, timeout=30,
                                      creationflags=0x08000000).returncode == 0 for rel in originals)
        gui.results.append({"check": "the edited sources are restored (git diff is empty)", "ok": restored})
        gui._save()


if __name__ == "__main__":
    run_port(run)
