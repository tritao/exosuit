"""Retire the Haxeon compiler workers a build leaves resident.

A build's compiler worker stays for HAXEON_COMPILER_IDLE_SECONDS (90 by default) after its last request, so a rebuild
soon after reuses its warm state. After scripts/build.py the workers of the four builds hold about 4.7 GB (the
graphical one alone 3.4 GB) for that minute and a half. A one-off build does not need them, so it retires them when it
ends, the way haxeon's own client retires the workers it no longer needs (CompilerClient.retireWorkers): a Retire
request over the worker's loopback socket. A live worker refuses it and keeps its patch baseline, so a running
`scripts/run.py --live` session is not disturbed. EXOSUIT_KEEP_COMPILER_WORKERS=1 keeps them resident.

The wire format is haxeon's compiler.tools.CompilerServerProtocol: the worker publishes {port, token, pid, idleSeconds,
canRetire} in `<session dir>/<64 hex>-<16 hex>.json`; a request is a little-endian 32-bit length and that much JSON
carrying the token; each answer is a line of JSON, and Retire is answered with {"status": 0} when the worker stops.
"""

from __future__ import annotations

import json
import os
import re
import socket
import struct
from pathlib import Path

_STATE_NAME = re.compile(r"^[0-9a-f]{64}-[0-9a-f]{16}\.json$")


def session_directory() -> Path:
    """Where the workers publish their state: CompilerClient.sessionDirectory's rule."""
    configured = os.environ.get("HAXEON_COMPILER_SESSION_DIR")
    if configured:
        return Path(configured)
    local = os.environ.get("LOCALAPPDATA") if os.name == "nt" else None
    if local:
        return Path(local) / "haxeon" / "compiler"
    cache = os.environ.get("XDG_CACHE_HOME") or str(Path(os.environ.get("USERPROFILE" if os.name == "nt" else "HOME", "~")) / ".cache")
    return Path(cache).expanduser() / "haxeon" / "compiler"


def _retire(state: dict) -> bool:
    payload = json.dumps({"token": state["token"], "retire": True}).encode()
    try:
        with socket.create_connection(("127.0.0.1", int(state["port"])), timeout=0.5) as connection:
            connection.settimeout(2)
            connection.sendall(struct.pack("<i", len(payload)) + payload)
            line = connection.makefile("rb").readline()
        return json.loads(line or b"{}").get("status") == 0
    except (OSError, ValueError):
        return False


def retire_since(started: float) -> int:
    """Retires the workers whose state changed at or after `started` (the epoch time a build began): the ones this build
    used, since a worker republishes its state after each request. Returns how many stopped."""
    if os.environ.get("EXOSUIT_KEEP_COMPILER_WORKERS") == "1":
        return 0
    directory = session_directory()
    try:
        entries = list(directory.iterdir())
    except OSError:
        return 0
    retired = 0
    for path in entries:
        if not _STATE_NAME.match(path.name):
            continue
        try:
            if path.stat().st_mtime < started - 1:
                continue
            state = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if not isinstance(state, dict) or not state.get("canRetire") or not isinstance(state.get("port"), int) \
                or not isinstance(state.get("token"), str):
            continue
        if _retire(state):
            retired += 1
    return retired


def report(started: float) -> None:
    """Retires this build's workers and says so, for the build scripts."""
    retired = retire_since(started)
    if retired:
        print(f"== retired {retired} compiler worker{'s' if retired != 1 else ''} this build left resident"
              " (EXOSUIT_KEEP_COMPILER_WORKERS=1 keeps them)", flush=True)
