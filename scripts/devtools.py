#!/usr/bin/env python3
"""Build and run the standalone Haxeon DevTools UI."""
from pathlib import Path
import os
import subprocess
import socket
import sys

from haxeon_cli import run_cli
from haxeon_paths import hl, vm_dir


def build_bridge(root: Path, home: Path, bridge: Path) -> None:
    """Builds the profiler bridge with the checkout's self-hosted compiler (`bootstrap/compiler.hl`) on its VM, as the
    Haxeon CLI is built (haxeon build.CompilerSources.selfHostedArguments), so no stock Haxe is needed."""
    compiler = home / "bootstrap" / "compiler.hl"
    if not compiler.is_file():
        raise SystemExit(f"Cannot build the profiler bridge: {compiler} is missing; build Haxeon first")
    bridge.parent.mkdir(parents=True, exist_ok=True)
    roots = ["src", "stdlib", "lib/portable"]
    sources = [path.relative_to(home).as_posix() for name in roots for path in (home / name).rglob("*.hx")]
    sources += [path.as_posix() for path in (root / "devtools/bridge").rglob("*.hx")]
    listing = bridge.parent / "profiler-sources.txt"
    listing.write_text("\n".join(sorted(sources)) + "\n", encoding="utf-8")
    variable = "PATH" if os.name == "nt" else "DYLD_LIBRARY_PATH" if sys.platform == "darwin" else "LD_LIBRARY_PATH"
    environment = dict(os.environ)
    environment[variable] = os.pathsep.join([str(vm_dir(home)), str(home / "out"), os.environ.get(variable, "")])
    subprocess.run([str(hl(home)), str(compiler), "--build-mode=release", "--entry=ProfilerBridge",
                    *(f"--root={name}" for name in roots), f"--root={(root / 'devtools/bridge').as_posix()}",
                    f"--sources-file={listing}", f"--output={bridge}"], cwd=home, env=environment, check=True)


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    home = Path(os.environ.get("HAXEON_ROOT", root / "haxeon")).resolve()
    environment = {}
    native = home / "out/packages/ui/native"
    libraries = [native, native / "nativekit", native / "nativekit/modules/gpu"]
    variable = "PATH" if os.name == "nt" else "DYLD_LIBRARY_PATH" if sys.platform == "darwin" else "LD_LIBRARY_PATH"
    environment[variable] = os.pathsep.join([*(str(p) for p in libraries), os.environ.get(variable, "")])
    if "--launch-exosuit" in sys.argv[1:]:
        status = run_cli(root, ["build", "--project", str(root / "graphical/haxeon.json")], environment)
        if status != 0:
            return status
        with socket.socket() as reserve:
            reserve.bind(("127.0.0.1", 0))
            port = reserve.getsockname()[1]
        environment.update(EXOSUIT_PROJECT_ROOT=str(root), EXOSUIT_HAXEON_CLI_PYTHON=sys.executable,
                           EXOSUIT_DEVTOOLS_PROFILER_PORT=str(port), HAXEON_HOME=str(home), HAXEON_ROOT=str(home),
                           HL_GC_CONCURRENT_MARK=os.environ.get("HL_GC_CONCURRENT_MARK") or "1")
        libraries += [home / "out", vm_dir(home)]
        libraries += sorted(p for p in (root / "graphical/build/host/native").iterdir() if p.is_dir())
        environment[variable] = os.pathsep.join([*(str(p) for p in libraries), os.environ.get(variable, "")])
        arguments = [arg for arg in sys.argv[1:] if arg != "--launch-exosuit"]
        return subprocess.run([str(hl(home)), "--diagnostics", str(port),
                               str(root / "graphical/build/host/main.hl"), "--open-devtools", *arguments],
                              cwd=root, env=dict(os.environ, **environment)).returncode
    if any(arg.startswith(("--profiler-port=", "--profile-capture=")) for arg in sys.argv[1:]):
        suffix = ".exe" if os.name == "nt" else ""
        bridge = root / "devtools/build/profiler.hl"
        build_bridge(root, home, bridge)
        environment.update(HAXEON_DEVTOOLS_BRIDGE=str(bridge), HAXEON_DEVTOOLS_RUNTIME=str(hl(home)))
        environment["HAXEON_DEVTOOLS_PROFILER_TOOL"] = str(vm_dir(home) / ("hlprof-live" + suffix))
    return run_cli(root, ["run", "--project", str(root / "devtools/haxeon.json"), "--", *sys.argv[1:]], environment)


if __name__ == "__main__":
    sys.exit(main())
