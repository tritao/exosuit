#!/usr/bin/env python3
"""Verify 16 KB ELF LOAD segment alignment on Android native shared libraries.

Uses NDK llvm-readelf -lW and asserts:
  - llvm-readelf is present (unless --allow-missing-readelf is explicitly passed)
  - at least one .so exists in --lib-dir
  - every .so has at least one LOAD program header
  - every LOAD program header has alignment >= 0x4000 and a multiple of 0x4000
"""

from __future__ import annotations

import argparse
import os
import pathlib
import re
import subprocess
import sys

PAGE_ALIGN_16K = 0x4000
LOAD_LINE_RE = re.compile(r"^\s*LOAD\s+")


def is_executable_file(path: pathlib.Path) -> bool:
    if not path.is_file():
        return False
    if os.name == "nt":
        return True
    return os.access(path, os.X_OK)


def verify_directory(readelf: pathlib.Path, lib_dir: pathlib.Path, abi: str, allow_missing_readelf: bool) -> int:
    if not is_executable_file(readelf):
        if allow_missing_readelf:
            print(
                f"Warning: llvm-readelf not found at {readelf}; skipping 16 KB alignment verification ({abi})",
                file=sys.stderr,
            )
            return 0
        print(f"FAIL: llvm-readelf not found or not executable at {readelf}", file=sys.stderr)
        return 1

    if not lib_dir.is_dir():
        print(f"FAIL: library directory does not exist: {lib_dir}", file=sys.stderr)
        return 1

    libraries = sorted(lib_dir.glob("*.so"))
    if not libraries:
        print(f"FAIL: no .so files found in {lib_dir} ({abi})", file=sys.stderr)
        return 1

    failures: list[str] = []
    for lib in libraries:
        try:
            result = subprocess.run(
                [str(readelf), "-lW", str(lib)],
                check=True,
                capture_output=True,
                text=True,
            )
        except (OSError, subprocess.CalledProcessError) as exc:
            failures.append(f"{lib.name} ({abi}): llvm-readelf failed: {exc}")
            continue

        loads = [line for line in result.stdout.splitlines() if LOAD_LINE_RE.match(line)]
        if not loads:
            failures.append(f"{lib.name} ({abi}): no LOAD program headers found")
            continue

        lib_failed = False
        for line in loads:
            parts = line.split()
            align_text = parts[-1] if parts else ""
            try:
                align = int(align_text, 0)
            except ValueError:
                failures.append(f"{lib.name} ({abi}): could not parse LOAD alignment from line: {line.strip()}")
                lib_failed = True
                continue
            if align < PAGE_ALIGN_16K or (align % PAGE_ALIGN_16K) != 0:
                failures.append(
                    f"{lib.name} ({abi}): LOAD segment align {align_text} (expected >= 0x4000 and multiple of 0x4000)"
                )
                lib_failed = True

        if not lib_failed:
            print(f"OK 16 KB aligned ({abi}): {lib.name} ({len(loads)} LOAD segments)")

    if failures:
        for item in failures:
            print(f"FAIL: {item}", file=sys.stderr)
        return 1

    print(f"16 KB ELF alignment verified ({abi}): {len(libraries)} shared libraries OK")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify 16 KB ELF LOAD alignment on Android .so libraries.")
    parser.add_argument("--readelf", required=True, help="Path to NDK llvm-readelf binary.")
    parser.add_argument("--lib-dir", required=True, help="Directory containing .so libraries to inspect.")
    parser.add_argument("--abi", default="", help="ABI label for log output (defaults to lib-dir basename).")
    parser.add_argument(
        "--allow-missing-readelf",
        action="store_true",
        help="Warn and succeed if llvm-readelf is missing (for local Debug builds only; never use in Release or CI).",
    )
    args = parser.parse_args(argv)
    lib_dir = pathlib.Path(args.lib_dir)
    abi = args.abi or lib_dir.name
    return verify_directory(pathlib.Path(args.readelf), lib_dir, abi, args.allow_missing_readelf)


if __name__ == "__main__":
    raise SystemExit(main())
