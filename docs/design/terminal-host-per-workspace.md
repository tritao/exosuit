# One terminal host per workspace (design note, not implemented)

Status: proposal, 2026-12-05. Today every terminal has its own host process (docs/design/terminal-host-status.md,
`workspace.runtime.TerminalHosts.spawn`): a HashLink VM running `terminal-host.hl --terminal-host DIR` from the private
runtime copy. This note sizes what one host per workspace would save and what it would take.

## What a host costs now

Measured by the memory baseline (track F, 2026-12-05, Windows, RSS):

| State | Per host |
|---|---|
| idle shell, fresh | 64 MB |
| after heavy output (scrollback filling) | 96 to 107 MB |
| 3 terminals | 268 MB together |

Most of the idle 64 MB does not depend on the terminal: the VM, the JIT-compiled program, the native libraries
(nativekit, terminalkit, processkit), the collector's first pages and the C runtime heap. The terminal's own state is
small when idle: the emulator's screen and the first rows of history, the PTY and pipe buffers, the outgoing queue
(at most 512 KiB unacknowledged). What grows with output is the emulator's history (`SCROLLBACK_ROWS` = 10000 rows,
native memory in terminalkit): about 30 to 40 MB at full history for a wide terminal. Sharing a process does not
shrink that.

## Estimate for one host per workspace

Per extra terminal in a shared host: about 4 to 8 MB idle, plus its history as now. Saving: about 55 to 60 MB per
terminal beyond the first in a workspace (the VM base no longer repeated).

| Terminals in a workspace | Now (idle) | Shared host (idle, estimate) | Saved |
|---|---|---|---|
| 1 | 64 MB | 64 MB | 0 |
| 3 | 192 MB (268 MB measured after output) | ~75 MB (~150 MB after the same output) | ~115 MB |
| 6 | 384 MB | ~95 MB | ~290 MB |

The per-terminal figure should be checked with `std.memory.Collector` counters and a VMMap of a host before and after
a second terminal is added; nothing above was measured in a shared host.

## Design

Keep everything the service, exohost and the views see per terminal; share only the process.

- **Folders stay per terminal.** `terminal-hosts/<id>/` keeps `spec.bin`, `host.json`, `terminal.json`,
  `screen.bin` and `host.log`. `host.json` names the shared pid and that terminal's own pipe and token, so
  `TerminalHosts.adopt`, `lastScreen` and exohost's listing do not change.
- **Pipes stay per terminal.** The host listens on one pipe per terminal on its `NativeRpcHub` (it is already event
  driven), so `HostedPtyBackend` and the protocol (version 2) do not change.
- **A control pipe per workspace host**, named in `terminal-hosts/host.json` (pid, executable, control pipe,
  token, runtime copy). `TerminalHosts.spawn` writes the terminal's `spec.bin` as now, then sends ADD(folder) to the
  running host of the same runtime copy, or starts one with `--terminal-hosts DIR` when there is none (or it is from
  another build: a host cannot take new code, so hosts are per workspace and runtime copy).
- **Inside the host**, `TerminalHostMain.serve`'s per-terminal state (emulator, PTY, waiting connections, owner,
  outgoing queue, screen save timer) becomes a `HostedTerminal` object; the loop polls all of them. The workspace-gone
  check runs once per host.
- **Ending.** END and KILL end one terminal. The host exits when its last terminal has ended and its screen is
  written. Close Terminal must no longer kill the pid after 5 seconds (`TerminalHosts.reap`): that would take the
  workspace's other terminals with it; it can kill only when the host holds no other terminal.
- **exohost.** "End terminal" for one terminal goes over its pipe (END, KILL) instead of killing the pid; "end all
  terminals of a workspace" can still kill the pid. The tray lists terminals from the folders, unchanged.
- **Mixed builds.** Old per-terminal hosts keep running and are adopted as now (their `host.json` is per terminal);
  only new terminals go to a shared host.

## Costs and risks

- **Isolation.** A crash in the emulator, a native library or the VM ends every terminal of the workspace, not one.
  Keeping terminals alive is the point of hosts, so this is the main cost. Their last screens survive on disk.
- **One slow terminal** (a program flooding output) shares the host's thread with the others; the credit scheme bounds
  memory but not latency.
- **Size of the change:** TerminalHostMain (490 lines, written around one terminal), TerminalHosts spawn/end/reap/
  endExited, exohost's terminal end paths, scripts/test-terminal-hosts.py and test-workspace-terminals.py. Not a
  contained change; it should be its own track, with a crash-isolation decision first.

## Cheaper steps first

1. Give the host a lower collector trigger (`std.memory.Collector.setTriggerFraction` / `setMinimumTriggerBytes`) and
   replace its `hl.Gc.major()` after large screen saves with `Collector.collectFully()`, which gives empty pages back
   (D-PLAN M3). Lowers each host's heap headroom with no design change.
2. Shorter idle history (`SCROLLBACK_ROWS`), or history kept compressed once off screen: that is the part that grows
   to 30 to 40 MB per busy terminal, and sharing the process does not touch it.
