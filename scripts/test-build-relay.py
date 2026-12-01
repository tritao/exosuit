#!/usr/bin/env python3
"""scripts/build.py relays each parallel build's output line by line, and stops waiting for it when the build ends.

A build can leave a process running that holds its output pipe open (a resident compiler worker). Checks that such a build
still delivers every line it wrote, with the project prefix, that the run returns in bounded time instead of waiting for the
holder, and that the exit status is the build's own. Work run beside the builds (the naming adapter's npm install) is
relayed under its own prefix and waited for.
"""

from __future__ import annotations

import io
import subprocess
import sys
import tempfile
import time
from contextlib import redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build  # noqa: E402

LINES = 3000
HOLD_SECONDS = 40
LIMIT_SECONDS = 20

CHILD = """\
import subprocess, sys
holder = subprocess.Popen([sys.executable, "-c", "import time; time.sleep({hold})"])
open(sys.argv[1], "w").write(str(holder.pid))
for index in range({lines}):
    print("line", index)
print("last line", flush=True)
sys.exit({status})
"""


def beside(log) -> None:
    time.sleep(0.5)
    log("added 1 package")
    log("beside done")


def run_build(status: int) -> tuple[int, list[str], float, int]:
    with tempfile.TemporaryDirectory(prefix="build-relay-") as folder:
        pid_file = Path(folder) / "holder.pid"
        code = CHILD.format(hold=HOLD_SECONDS, lines=LINES, status=status)
        build.run_cli = lambda *args, **kwargs: 0
        build.cli_command = lambda root, arguments: ([sys.executable, "-c", code, str(pid_file)], None)
        captured = io.StringIO()
        started = time.monotonic()
        with redirect_stdout(captured):
            result = build.build_in_parallel(Path(folder), ["app"], lambda project: [], beside)
        elapsed = time.monotonic() - started
        holder = int(pid_file.read_text())
        # The holder must have outlived the run, or the test did not exercise a held pipe.
        alive = subprocess.run(["tasklist", "/FI", f"PID eq {holder}"], stdout=subprocess.PIPE, text=True).stdout if sys.platform == "win32" else ""
        if sys.platform == "win32":
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(holder)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            assert str(holder) in alive, "the grandchild was gone before the run returned, so no pipe was held"
        else:
            import os, signal
            try:
                os.kill(holder, 0)
                os.kill(holder, signal.SIGKILL)
            except ProcessLookupError:
                raise AssertionError("the grandchild was gone before the run returned, so no pipe was held")
        return result, captured.getvalue().splitlines(), elapsed, holder


def main() -> int:
    result, lines, elapsed, _ = run_build(0)
    assert result == 0, f"exit status {result}, expected 0"
    assert elapsed < LIMIT_SECONDS, f"the run took {elapsed:.0f} s: it waited for the process holding the pipe"
    relayed = [line for line in lines if line.startswith("[app] line ")]
    assert relayed == [f"[app] line {index}" for index in range(LINES)], f"{len(relayed)} of {LINES} lines were relayed in order"
    assert "[app] last line" in lines, "the last line the build wrote was lost"
    assert any("output pipe still held open" in line for line in lines), "the held pipe was not reported"
    assert any(line.startswith("== app built") for line in lines), "no result line for the build"
    assert "[agent/naming] added 1 package" in lines and "[agent/naming] beside done" in lines, \
        "the work beside the builds was not relayed under its prefix"
    assert lines.index("[agent/naming] beside done") < next(index for index, line in enumerate(lines) if line.startswith("== 1 builds")), \
        "the run reported before the work beside the builds finished"

    result, lines, elapsed, _ = run_build(3)
    assert result == 3, f"a failed build returned {result}, expected 3"
    assert "[app] last line" in lines and any("FAILED (exit 3)" in line for line in lines), "a failed build's output or result was lost"
    print(f"PASS: build.py relays all output of a build that leaves its pipe held, and returns in {elapsed:.0f} s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
