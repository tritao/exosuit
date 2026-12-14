#!/usr/bin/env python3
"""Run the graphical app with the Haxeon CLI."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

from exohost import library_path, library_variable
from haxeon_cli import cli_command, run_cli, with_msvc_environment
from prepare_agent_naming import prepare
import toolchain_repair


def _windows_npm_codex_environment() -> dict[str, str]:
    """Use the npm Codex CLI directly instead of another codex.exe earlier on PATH."""
    if os.name != "nt" or os.environ.get("EXOSUIT_CODEX_BIN"):
        return {}
    shim = shutil.which("codex.cmd")
    if shim is None:
        return {}
    directory = Path(shim).resolve().parent
    node = directory / "node.exe"
    cli = directory / "node_modules" / "@openai" / "codex" / "bin" / "codex.js"
    if not node.is_file() or not cli.is_file():
        return {}
    return {
        "EXOSUIT_CODEX_BIN": str(node),
        "EXOSUIT_CODEX_SCRIPT": str(cli),
    }


def _enable_windows_console() -> None:
    """Enable UTF-8 output and ANSI virtual terminal processing on Windows consoles."""
    if os.name != "nt":
        return
    try:
        import ctypes
        kernel32 = ctypes.windll.kernel32
        kernel32.SetConsoleOutputCP(65001)
        enable_vt = 0x0004  # ENABLE_VIRTUAL_TERMINAL_PROCESSING
        for handle_id in (-11, -12):  # STD_OUTPUT_HANDLE, STD_ERROR_HANDLE
            handle = kernel32.GetStdHandle(handle_id)
            if handle and handle != -1:
                mode = ctypes.c_uint32()
                if kernel32.GetConsoleMode(handle, ctypes.byref(mode)):
                    kernel32.SetConsoleMode(handle, mode.value | enable_vt)
    except Exception:
        pass
    for stream in (sys.stdout, sys.stderr):
        try:
            if hasattr(stream, "reconfigure"):
                stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


def _use_color() -> bool:
    return not os.environ.get("NO_COLOR") and os.environ.get("TERM") != "dumb" and sys.stdout.isatty()


def _enable_core_dumps() -> None:
    if os.name == "nt":
        return

    try:
        import resource
    except ImportError:
        return

    if os.environ.get("EXOSUIT_DEV_CORE_DUMPS", "1") == "0":
        return
    _, hard_limit = resource.getrlimit(resource.RLIMIT_CORE)
    resource.setrlimit(resource.RLIMIT_CORE, (hard_limit, hard_limit))
    if hard_limit == 0:
        print("Core dumps are disabled by the shell hard limit; start from a shell with a nonzero core limit.", file=sys.stderr)


def main() -> int:
    _enable_windows_console()
    root_dir = Path(__file__).resolve().parent.parent
    self_hosted = os.environ.get("HAXEON_SELF_HOSTED", "0") == "1"
    agent_arguments = ["build", "--project", str(root_dir / "agent" / "haxeon.json")]
    if self_hosted:
        agent_arguments.append("--self-hosted")
    try:
        # A missing or half-deleted haxeon/.tools (no ccache.exe the native caches launch through) is repaired with the
        # bootstrap scripts/build-windows.ps1 runs, instead of failing deep inside the Haxeon CLI. The pinned Haxe is not
        # needed on Windows and is not repaired (scripts/toolchain_repair.py).
        if os.name == "nt" and "HAXEON_BIN" not in os.environ:
            toolchain_repair.ensure(Path(os.environ.get("HAXEON_ROOT") or root_dir / "haxeon").expanduser().resolve())
        prepare(root_dir)
        # A plain run builds the agent beside the app (below): both are usually up to date, and each check takes seconds.
        agent_command, agent_environment = cli_command(root_dir, agent_arguments)
        agent_build = subprocess.Popen(agent_command, env=agent_environment)
        if not _plain_run(sys.argv[1:]):
            status = agent_build.wait()
            agent_build = None
            if status != 0:
                return status
    except OSError as error:
        print(f"Unable to build the workspace agent: {error}", file=sys.stderr)
        return 127
    except RuntimeError as error:
        print(f"Unable to build the workspace agent: {error}", file=sys.stderr)
        return 127

    # --watch rebuilds and relaunches the app after source edits. --live (haxeon's own `run --watch`) patches Haxe
    # edits into the running app instead of relaunching it. --profile records each launch with the
    # profiler and writes a Perfetto trace when it ends; the other --profile-* options (start, duration,
    # max size, window) go to haxeon with it. --strict-live is --live that reports an edit it cannot patch
    # instead of reloading the app, so an unexpected reload shows. The rest is forwarded to the app.
    watch = "--watch" in sys.argv[1:]
    strict_live = "--strict-live" in sys.argv[1:]
    live = strict_live or "--live" in sys.argv[1:]
    profile_arguments = [argument for argument in sys.argv[1:] if argument == "--profile" or argument.startswith("--profile=") or argument.startswith("--profile-")]
    app_arguments = [
        argument
        for argument in sys.argv[1:]
        if argument not in ("--watch", "--live", "--strict-live") and argument not in profile_arguments
    ]
    arguments = [
        "run",
        "--gc-concurrent-mark",
        "--project",
        str(root_dir / "graphical" / "haxeon.json"),
    ]
    if self_hosted:
        arguments.append("--self-hosted")
    if watch or live:
        arguments.append("--watch")
    if watch and not live:
        # haxeon patches a watched app by itself; plain --watch keeps relaunching it.
        arguments.append("--restart")
    if live:
        # Live builds carry patch history and must not overwrite the ordinary app build.
        arguments.extend(["--output", str(root_dir / "graphical" / "build" / "host" / "live.hl")])
    if strict_live:
        arguments.append("--strict-live")
    # The live watch prints each rebuild's compiler phase reports at `detailed`; scripts that time live edits read them
    # from the watch events (docs/benchmarks/perf-harness/gui_scenarios/live_edits.py).
    live_verbosity = os.environ.get("EXOSUIT_LIVE_VERBOSITY")
    if (watch or live) and live_verbosity:
        arguments.append("--verbosity=" + live_verbosity)
    arguments.extend(profile_arguments)
    # A plain run has haxeon build the app and write how to launch it, and launches it here: `haxeon run` would stay
    # resident as the app's parent for the window's lifetime (111 MB) only to wait for it. --watch, --live and --profile
    # need haxeon running beside the app.
    launch_plan = None if watch or live or profile_arguments else root_dir / "graphical" / "build" / "host" / "launch-plan.json"
    if launch_plan is not None:
        arguments.extend(["--launch-plan", str(launch_plan)])
    arguments.extend(["--", *app_arguments])

    try:
        environment = {
            "EXOSUIT_AGENT_LAUNCHER": str(root_dir / "agent" / "build" / "host" / "main.hl"),
            "EXOSUIT_HAXEON_CLI_PYTHON": sys.executable,
            "EXOSUIT_PROJECT_ROOT": str(root_dir),
            # The source-tree launcher is a development entry point. Abort at
            # native text-layout failures before caught exceptions dispose state.
            "NKUI_DUMP_ON_TEXT_LAYOUT_FAILURE": os.environ.get("EXOSUIT_DEV_CORE_DUMPS", "1"),
        }
        environment.update(_windows_npm_codex_environment())
        _enable_core_dumps()
        if launch_plan is None:
            return run_cli(root_dir, arguments, environment)
        launch_plan.unlink(missing_ok=True)
        # The app gets the environment without the MSVC developer variables the CLI is given (with_msvc_environment).
        command, environment = cli_command(root_dir, arguments, environment, msvc=False)
        cli_environment = dict(environment)
        with_msvc_environment(cli_environment)
        status = subprocess.run(command, env=cli_environment, check=False).returncode
        agent_status = agent_build.wait() if agent_build is not None else 0
        if agent_status != 0:
            print("Unable to build the workspace agent", file=sys.stderr)
            return agent_status
        if status != 0:
            return status
        return _launch(json.loads(launch_plan.read_text(encoding="utf-8")), environment)
    except OSError as error:
        print(f"Unable to run the Haxeon CLI: {error}", file=sys.stderr)
        return 127
    except RuntimeError as error:
        print(f"Unable to prepare the Haxeon CLI: {error}", file=sys.stderr)
        return 127
    finally:
        # The agent build started beside a plain run is never left running behind a run that ended early.
        if agent_build is not None and agent_build.poll() is None:
            agent_build.wait()


def _plain_run(arguments: list[str]) -> bool:
    """Whether this run builds the app and launches it itself (no --watch, --live or --profile, see main)."""
    return not any(argument in ("--watch", "--live", "--strict-live") or argument == "--profile"
                   or argument.startswith("--profile=") or argument.startswith("--profile-") for argument in arguments)


def _launch(plan: dict, environment: dict[str, str]) -> int:
    """Runs the app as `haxeon run` would (HaxeonCli: ProcessRunner.run of the plan's command), with the CLI's
    environment and the plan's additions (the native libraries' search path, HAXEON_INVOKED_FROM)."""
    environment = {**environment, **plan.get("environment", {})}
    # haxeon main writes the plan's environment from a Map, which its Json.stringify prints as {}: the native libraries'
    # search path is lost and the app fails at its first native call ("Failed to load library nativekit.dll"). Add it by
    # the rule exohost's launcher uses (native/* beside the program, the runtime's directory, haxeon's out).
    variable = library_variable()
    if variable not in plan.get("environment", {}):
        haxeon = Path(os.environ.get("HAXEON_ROOT") or Path(__file__).resolve().parent.parent / "haxeon")
        environment[variable] = library_path(Path(plan["program"]), Path(plan["command"]), haxeon,
                                             environment.get(variable, os.environ.get(variable, "")))
    command = [plan["command"], *plan["arguments"]]
    program = plan.get("program", plan["command"])
    prefix = "\x1b[1;36mLaunching\x1b[0m" if _use_color() else "Launching"
    print(f"{prefix} {program}", flush=True)
    if os.name != "nt":
        # The app takes this process's place: nothing stays resident above it.
        os.chdir(plan["cwd"])
        os.execve(command[0], command, environment)
    return subprocess.run(command, cwd=plan["cwd"], env=environment, check=False).returncode


if __name__ == "__main__":
    sys.exit(main())
