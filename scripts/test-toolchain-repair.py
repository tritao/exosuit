#!/usr/bin/env python3
"""scripts/run.py repairs a Haxeon toolchain with a tool missing: it runs the bootstrap build-windows.ps1 runs.

Runs on a fixture Haxeon root in a temporary folder, so it needs no build and never touches this checkout's haxeon/.tools:
a native CMake cache under out/native-cache that launches the compiler through <root>/.tools/ccache/ccache.exe, and a
cmake/Bootstrap.cmake that puts that file back. Checks that a missing ccache is noticed (because the cache launches
through it), that a missing haxe is not (the Windows build does not need it), that the repair restores ccache, and that a
complete toolchain is not bootstrapped again.
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import toolchain_repair  # noqa: E402

BOOTSTRAP = """\
get_filename_component(root "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
file(MAKE_DIRECTORY "${root}/.tools/ccache")
file(WRITE "${root}/.tools/ccache/ccache.exe" "stub")
file(APPEND "${root}/bootstrap-runs.txt" "run\n")
"""


def make_fixture(root: Path) -> Path:
    ccache = root / ".tools" / "ccache" / "ccache.exe"
    ccache.parent.mkdir(parents=True)
    ccache.write_text("stub")
    (root / ".tools" / "haxe").mkdir()
    (root / ".tools" / "haxe" / "haxe.exe").write_text("stub")
    cache = root / "out" / "native-cache" / "pkg" / "hash" / "cmake-ninja"
    cache.mkdir(parents=True)
    (cache / "CMakeCache.txt").write_text(f"CMAKE_C_COMPILER_LAUNCHER:FILEPATH={ccache.as_posix()}\n")
    (root / "cmake").mkdir()
    (root / "cmake" / "Bootstrap.cmake").write_text(BOOTSTRAP)
    return ccache


def main() -> int:
    if shutil.which("cmake") is None:
        # No cmake on this PATH: stand in for the bootstrap that would run it, so the rest of the repair still runs.
        def stand_in(root: Path) -> None:
            (root / ".tools" / "ccache").mkdir(parents=True, exist_ok=True)
            (root / ".tools" / "ccache" / "ccache.exe").write_text("stub")
            with (root / "bootstrap-runs.txt").open("a") as runs:
                runs.write("run\n")
        toolchain_repair.bootstrap = stand_in
    else:
        # The real bootstrap builds with Visual Studio; the fixture's script needs only cmake.
        toolchain_repair.visual_studio_environment = lambda: os.environ.copy()
    with tempfile.TemporaryDirectory(prefix="toolchain-repair-") as folder:
        root = Path(folder)
        ccache = make_fixture(root)
        runs = root / "bootstrap-runs.txt"
        assert toolchain_repair.cached_launchers(root) == {ccache}, f"the cache's launcher was not found: {toolchain_repair.cached_launchers(root)}"
        assert toolchain_repair.missing_tools(root) == [], f"a complete toolchain reports missing tools: {toolchain_repair.missing_tools(root)}"
        assert toolchain_repair.ensure(root) == [] and not runs.exists(), "a complete toolchain was bootstrapped"

        shutil.rmtree(root / ".tools" / "haxe")
        assert toolchain_repair.missing_tools(root) == [], f"a missing haxe was counted: {toolchain_repair.missing_tools(root)}"

        shutil.rmtree(root / ".tools" / "ccache")
        missing = toolchain_repair.missing_tools(root)
        assert len(missing) == 1 and "ccache" in missing[0], f"a missing ccache that the native cache uses was not noticed: {missing}"
        repaired = toolchain_repair.ensure(root)
        assert repaired == missing, f"ensure reported {repaired}, expected {missing}"
        assert ccache.is_file(), "the repair did not put ccache back"
        assert toolchain_repair.missing_tools(root) == [], f"still missing after the repair: {toolchain_repair.missing_tools(root)}"
        assert toolchain_repair.ensure(root) == [], "a complete toolchain was bootstrapped again"
        assert len(runs.read_text().split()) == 1, f"the bootstrap ran {len(runs.read_text().split())} times, expected once"
    print("PASS: run.py's toolchain repair restores a missing ccache with the bootstrap and does not need haxe")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
