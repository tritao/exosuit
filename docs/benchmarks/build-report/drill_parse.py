#!/usr/bin/env python3
"""Parses the drill-down passes of a cold-e2e run into drill.json, which build_anatomy.py embeds in the page.

Inputs, all under the drill folder:
  <app>-compile/compile.log      haxeon compiler at --verbosity=diagnostic (driver and compiler phases, IR passes,
                                 frontend stages, allocations)
  haxe-cli/times.log.err         stock Haxe --times for the haxeon CLI compile
  cmake/configures-summary.json  CMake --profiling-format=google-trace, summarised
  cmake/configures.json          quiet replay wall time of each configure
  msvc/<source>.timing.txt       MSVC /Bt+ /d1reportTime /d2cgsummary of the slowest compiles

Usage: drill_parse.py <drill folder>
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path


def number(text: str) -> float:
    try:
        return float(text)
    except ValueError:
        return 0.0


def parse_haxeon(log: Path) -> dict:
    text = log.read_text(encoding="utf-8-sig", errors="replace")
    result: dict = {}
    driver = re.search(r"driver phases \(ms\): (.*)", text)
    if driver:
        result["driver"] = {k: number(v) for k, v in re.findall(r"([a-z-]+)=([\d.]+)", driver.group(1))}
    phases = re.search(r"compiler phases .*?\(ms\): (.*)", text)
    if phases:
        line = phases.group(1)
        # Nested "name=ms (child=ms ...)" groups: keep the nesting as a tree.
        tree, stack = [], []
        current = tree
        for token in re.finditer(r"([a-z][a-z-]*)=([\d.]+)|(\()|(\))", line):
            if token.group(1):
                node = {"name": token.group(1), "ms": number(token.group(2)), "children": []}
                current.append(node)
            elif token.group(3) and current:
                stack.append(current)
                current = current[-1]["children"]
            elif token.group(4) and stack:
                current = stack.pop()
        result["phases"] = [n for n in tree if not n["name"].endswith("bytes")]
    stages = re.search(r"^frontend (.*)$", text, re.M)
    if stages:
        result["frontend_stages"] = [
            {"name": m.group(1), "ms": number(m.group(2)), "mb": number(m.group(3)), "gcs": int(m.group(4)), "gc_ms": number(m.group(5))}
            for m in re.finditer(r"([a-z-]+)=(\d+)ms/(\d+)MB/\d+k/(\d+)gc\(([\d.]+)ms\)", stages.group(1))]
    passes = re.search(r"^ir passes \(ms/MB/k objects\): (.*)$", text, re.M)
    if passes:
        result["ir_passes"] = [{"name": m.group(1), "ms": int(m.group(2)), "mb": int(m.group(3))}
                               for m in re.finditer(r"([a-z0-9-]+)=(\d+)/(\d+)/\d+", passes.group(1))]
    allocation = re.search(r"^driver allocation phases: (.*)$", text, re.M)
    if allocation:
        values = dict(re.findall(r"([a-z-]+)=([\d.]+)", allocation.group(1)))
        result["allocation"] = {
            "bytes": sum(number(v) for k, v in values.items() if k.endswith("-bytes")),
            "gcs": sum(number(v) for k, v in values.items() if k.endswith("-gcs")),
            "gc_ms": sum(number(v) for k, v in values.items() if k.endswith("-gc-ms")),
        }
    return result


def parse_haxe_times(log: Path) -> list[dict]:
    rows = []
    for line in log.read_text(encoding="utf-8-sig", errors="replace").splitlines():
        m = re.match(r"^(\s*)([a-z][a-z ]*?)\s*\|\s*([\d.]+)\s*\|\s*(\d+)\s*\|\s*(\d+)\s*\|\s*(\d+)", line)
        if m and m.group(2) != "total":
            rows.append({"name": m.group(2).strip(), "depth": len(m.group(1)) // 2, "seconds": number(m.group(3)),
                         "percent": int(m.group(4)), "count": int(m.group(6))})
    return rows


def parse_msvc(path: Path) -> dict:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    result = {"source": path.name.replace(".timing.txt", ""), "front_end_s": 0.0, "back_end_s": 0.0}
    for line in lines:
        m = re.match(r"time\(.*\\(c1xx|c1|c2)\.dll\)=([\d.]+)s", line)
        if m:
            if m.group(1) == "c2":
                result["back_end_s"] += number(m.group(2))
            else:
                result["front_end_s"] += number(m.group(2))
    # Sections of /d1reportTime: "Include Headers:", "Class Definitions:", "Function Definitions:", each a count and
    # tab-indented "<name>: <s>s" lines; the depth is the number of tabs.
    section, entries = None, {}
    for line in lines:
        header = re.match(r"^(Include Headers|Class Definitions|Function Definitions):$", line)
        if header:
            section = header.group(1)
            entries[section] = []
            continue
        if section and re.match(r"^\tCount: (\d+)", line):
            entries[section + " count"] = int(line.split(":")[1])
            continue
        m = re.match(r"^(\t+)(.+): ([\d.]+)s$", line)
        if section and m:
            entries[section].append({"depth": len(m.group(1)) - 2, "name": m.group(2), "s": number(m.group(3))})
        elif section and not line.startswith("\t"):
            section = None
    headers = entries.get("Include Headers", [])
    top_level = [h for h in headers if h["depth"] == 0]
    result["headers_count"] = entries.get("Include Headers count", 0)
    result["headers_top"] = sorted(top_level, key=lambda h: -h["s"])[:15]
    result["headers_total_s"] = round(sum(h["s"] for h in top_level), 3)
    result["classes_count"] = entries.get("Class Definitions count", 0)
    result["classes_top"] = sorted(entries.get("Class Definitions", []), key=lambda h: -h["s"])[:10]
    result["functions_count"] = entries.get("Function Definitions count", 0)
    result["functions_top"] = sorted(entries.get("Function Definitions", []), key=lambda h: -h["s"])[:10]
    # /d2cgsummary
    text = "\n".join(lines)
    summary = re.search(r"Code Generation Summary\s+Total Function Count: (\d+)\s+Elapsed Time: ([\d.]+) sec\s+"
                        r"Total Compilation Time: ([\d.]+) sec", text)
    if summary:
        result["codegen"] = {"functions": int(summary.group(1)), "elapsed_s": number(summary.group(2)),
                             "total_s": number(summary.group(3))}
    slow = re.search(r"Anomalistic Compile Times: \d+\n((?:\t\t.*\n?)+)", text)
    if slow:
        result["codegen_slowest"] = [
            {"function": m.group(1)[:120], "s": number(m.group(2)), "instrs": int(m.group(3))}
            for m in re.finditer(r"\t\t(.+?): ([\d.]+) sec, (\d+) instrs", slow.group(1))][:12]
    return result


def main() -> int:
    drill = Path(sys.argv[1])
    out: dict = {"haxeon_compiles": {}, "msvc": []}
    for log in sorted(drill.glob("*-compile/compile.log")):
        out["haxeon_compiles"][log.parent.name.replace("-compile", "")] = parse_haxeon(log)
    times = drill / "haxe-cli" / "times.log.err"
    if times.exists():
        out["stock_haxe_cli"] = parse_haxe_times(times)
    summary = drill / "cmake" / "configures-summary.json"
    if summary.exists():
        out["cmake"] = json.loads(summary.read_text(encoding="utf-8"))
        replays = drill / "cmake" / "configures.json"
        if replays.exists():
            for row in json.loads(replays.read_text(encoding="utf-8-sig")):
                if row["name"] in out["cmake"]:
                    out["cmake"][row["name"]]["replay_s"] = row["seconds"]
    walls = {}
    compiles = drill / "msvc" / "compiles.json"
    if compiles.exists():
        for row in json.loads(compiles.read_text(encoding="utf-8-sig")):
            walls[Path(row["object"]).name.replace(".obj", "")] = row
    for timing in sorted((drill / "msvc").glob("*.timing.txt")):
        parsed = parse_msvc(timing)
        row = walls.get(parsed["source"])
        if row:
            parsed["replay_s"] = row["seconds"]
            parsed["tree"] = row["tree"]
            parsed["object"] = row["object"]
        out["msvc"].append(parsed)
    (drill / "drill.json").write_text(json.dumps(out, indent=1), encoding="utf-8")
    print(f"wrote {drill / 'drill.json'}: {len(out['haxeon_compiles'])} haxeon compiles, {len(out.get('cmake', {}))} configures, {len(out['msvc'])} MSVC compiles")
    return 0


if __name__ == "__main__":
    sys.exit(main())
