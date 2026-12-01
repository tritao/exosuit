#!/usr/bin/env python3
"""Install the pinned, metadata-only Claude SDK dependency during build, never daemon runtime."""
from __future__ import annotations

import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
from typing import Callable, Optional


def prepare(root: Path, required: bool = False, log: Optional[Callable[[str], None]] = None) -> bool:
    """Installs the adapter's node_modules unless they match its package-lock.json. With `log`, npm's output and this
    function's messages go to it line by line instead of to this process's own streams (scripts/build.py runs this beside
    the app builds and relays their output)."""
    def say(message: str) -> None:
        if log is None:
            print(message, file=sys.stderr)
        else:
            log(message)

    directory = root / 'agent' / 'naming'
    lock = directory / 'package-lock.json'
    digest = hashlib.sha256(lock.read_bytes()).hexdigest()
    modules = directory / 'node_modules'
    stamp = modules / '.exosuit-naming-lock'
    sdk = modules / '@anthropic-ai' / 'claude-agent-sdk' / 'sdk.mjs'
    if sdk.is_file() and stamp.is_file() and stamp.read_text() == digest:
        return True
    npm = shutil.which('npm')
    if not npm:
        if required:
            raise RuntimeError('npm is required to prepare the pinned Claude session metadata adapter')
        say('Claude native naming is unavailable until its metadata SDK is prepared with npm.')
        return False
    command = [npm, 'ci', '--omit=optional', '--omit=peer', '--ignore-scripts', '--no-audit', '--no-fund']
    try:
        if log is None:
            subprocess.run(command, cwd=directory, check=True, timeout=60)
        else:
            finished = subprocess.run(command, cwd=directory, timeout=60, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                      stderr=subprocess.STDOUT, text=True, errors='replace')
            for line in finished.stdout.splitlines():
                log(line)
            finished.check_returncode()
    except (OSError, subprocess.SubprocessError):
        if required:
            raise
        say('Claude metadata SDK preparation failed; native naming is unavailable. Workbench labels remain supported.')
        return False
    stamp.write_text(digest)
    return True


if __name__ == '__main__':
    prepare(Path(__file__).resolve().parent.parent, required=True)
