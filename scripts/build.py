#!/usr/bin/env python3
"""Build the agent, exohost and the graphical app with the Haxeon CLI."""

from __future__ import annotations

import os
import subprocess
import sys
import threading
import time
from pathlib import Path

import compiler_workers
from haxeon_cli import cli_command, run_cli
from prepare_agent_naming import prepare


def main() -> int:
    root_dir = Path(__file__).resolve().parent.parent
    self_hosted = os.environ.get("HAXEON_SELF_HOSTED", "0") == "1"
    # exohost is the per-user tray daemon that tracks the processes editors and workspaces start. The projects build at
    # the same time (`--serial` for one after another). They share the CMake trees of the native packages they have in
    # common (haxeon/out/native-cache), which a lock lets only one build use at a time; a build that needs one waits.
    projects = ["agent", "exohost", "graphical"]
    # `--only agent,exohost` (or `--only=agent,exohost`) builds just those, for a quick loop on one part.
    passed = sys.argv[1:]
    for index, argument in enumerate(passed):
        if argument == "--only" or argument.startswith("--only="):
            if argument == "--only":
                value = passed[index + 1] if index + 1 < len(passed) else ""
                end = index + 2
            else:
                value = argument[len("--only="):]
                end = index + 1
            chosen = value.split(",")
            if not value or not set(chosen) <= set(projects):
                print(f"--only takes a comma-separated list of {', '.join(projects)}", file=sys.stderr)
                return 2
            projects = [project for project in projects if project in chosen]
            passed = passed[:index] + passed[end:]
            break

    serial = "--serial" in passed
    passed = [argument for argument in passed if argument != "--serial"]
    started_at = time.time()
    try:
        # The Claude naming adapter belongs to the agent. Only the agent's runtime reads it (agent/naming/node_modules), so
        # parallel builds install it beside the compiles.
        naming = "agent" in projects
        # The terminal host is built on its own beside the agent: a small program starts much faster (TerminalHosts).
        builds = [part for project in projects for part in ([project, "agent/terminal-host"] if project == "agent" else [project])]

        def arguments_for(project: str) -> list[str]:
            arguments = ["build", "--project", str(root_dir / project / "haxeon.json")]
            if self_hosted:
                arguments.append("--self-hosted")
            return arguments + passed

        if serial or len(builds) == 1:
            if naming:
                prepare(root_dir)
            for project in builds:
                started = time.monotonic()
                status = run_cli(root_dir, arguments_for(project))
                if status != 0:
                    return status
                print(f"== {project} built in {time.monotonic() - started:.0f} s", flush=True)
            return 0
        return build_in_parallel(root_dir, builds, arguments_for,
                                 (lambda log: prepare(root_dir, log=log)) if naming else None)
    except (OSError, RuntimeError) as error:
        print(f"Unable to prepare the Haxeon CLI: {error}", file=sys.stderr)
        return 127
    finally:
        # The workers this build used would stay resident for their idle timeout (4.7 GB after a full build).
        compiler_workers.report(started_at)


def build_in_parallel(root_dir: Path, builds: list[str], arguments_for, beside=None) -> int:
    """Runs the project builds at once, each line of output prefixed with its project. The Haxe compile of each project
    is single-threaded, so the builds overlap well; native packages they share wait on the native-cache lock, as before.
    graphical, the longest, starts first. `--serial` builds one after another instead. `beside`, when given, runs at the
    same time (the naming adapter's npm install): it is called with a function that relays one line of its output, under
    the prefix `agent/naming`, and the run waits for it before it reports."""
    # Every CLI start checks that the CLI itself is up to date (scripts/haxeon runs cmake for it). Do that once, alone,
    # so the parallel starts never race to rebuild it in the same CMake tree.
    status = run_cli(root_dir, ["--version"], None) if os.name != "nt" else 0
    if status != 0:
        return status
    order = sorted(builds, key=lambda project: project != "graphical")
    beside_label = "agent/naming"
    width = max(len(project) for project in order)
    lock = threading.Lock()
    results: dict[str, tuple[int, float]] = {}

    def run(project: str) -> None:
        started = time.monotonic()
        command, environment = cli_command(root_dir, arguments_for(project))
        process = subprocess.Popen(command, env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   text=True, errors="replace", bufsize=1)
        assert process.stdout is not None
        output = process.stdout

        def relay() -> None:
            for line in output:
                with lock:
                    sys.stdout.write(f"[{project:<{width}}] {line}")
                    sys.stdout.flush()

        # The build ends when the CLI exits, not when its output pipe closes: a process it leaves running (a resident
        # compiler worker started by an older CLI) can hold the pipe open until it exits on its own. Everything the CLI
        # wrote is in the pipe by the time it exits, so a short wait still relays all of it.
        reader = threading.Thread(target=relay, daemon=True)
        reader.start()
        status = process.wait()
        reader.join(5)
        if reader.is_alive():
            with lock:
                print(f"[{project:<{width}}] (output pipe still held open by a process the build left running; not waiting for it)",
                      flush=True)
        results[project] = (status, time.monotonic() - started)
        with lock:
            outcome = f"built in {results[project][1]:.0f} s" if status == 0 else f"FAILED (exit {status})"
            print(f"== {project} {outcome}", flush=True)

    def relay_beside(line: str) -> None:
        with lock:
            sys.stdout.write(f"[{beside_label:<{width}}] {line}\n")
            sys.stdout.flush()

    def run_beside() -> None:
        try:
            beside(relay_beside)
        except Exception as error:  # A failure beside the builds is reported, not raised in a thread nobody joins on.
            relay_beside(f"failed: {error}")

    started = time.monotonic()
    threads = [threading.Thread(target=run, args=(project,)) for project in order]
    if beside is not None:
        threads.append(threading.Thread(target=run_beside))
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    failed = [project for project in builds if results.get(project, (1, 0))[0] != 0]
    print(f"== {len(builds)} builds in parallel: {time.monotonic() - started:.0f} s" + (f", failed: {', '.join(failed)}" if failed else ""),
          flush=True)
    return next((results[project][0] for project in builds if results.get(project, (1, 0))[0] != 0), 0)


if __name__ == "__main__":
    sys.exit(main())
