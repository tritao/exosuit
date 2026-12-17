# Agent notes

For Haxeon code, builds and migrations, follow [the Haxeon skill](haxeon/skills/haxeon/SKILL.md).

## Windows: error dialogs stall runs

On Windows a crashed or misconfigured program often does not exit. It shows a modal dialog and waits for someone to
press OK, so an unattended build, test or capture hangs with no output. Seen here:

- "The code execution cannot proceed because nativekit.dll was not found" (loader; the DLL's directory is not on PATH)
- HashLink "Fatal Error: Failed to load library ..." (`haxeon\out` not on PATH, or the native package's own DLL folder)
- MSVC Debug CRT "Debug Error! abort() has been called" and assert boxes
- Windows Error Reporting "... has stopped working"

Rules:

- Launch every built program, test executable, `ctest`, `hl.exe` and build through the guard, with a timeout that fits:
  `pwsh -NoProfile -File docs/benchmarks/perf-harness/run-guarded.ps1 -TimeoutSeconds N -Exe <program> "-ArgLine:<args>" [-Log file] [-WorkingDirectory dir]`
  It sets an error mode its children inherit (loader errors become exit codes, crashes skip Error Reporting), stops the
  whole process tree when a dialog appears anyway, prints the dialog's text and closes it. Exit 125: a dialog
  appeared. Exit 124: timeout.
- Prefer running a test executable directly through the guard over `ctest`: `ctest` starts tests with the default error
  mode, so a loader error there is drawn on the user's desktop before the guard can close it.
- Exit code -1073741515 (0xC0000135) means a DLL was not found. Fix PATH; it is not a test failure. Every `hl.exe` run
  should use the VM directory printed by `python scripts/haxeon_paths.py` (currently `haxeon\out\sdk\bin`).
  Put that directory and `haxeon\out` first on PATH, as `scripts/haxeon_cli.py` does.
- Build native tests Release or RelWithDebInfo, not Debug: Debug CRT asserts and `abort()` raise dialogs.
- If something seems stuck, look for a dialog before waiting longer:
  `Import-Module docs/benchmarks/perf-harness/guard.psm1; [PerfHarness.Windows]::Visible() | ? ClassName -eq '#32770'`
- GUI captures (which move the real mouse) run only through `docs/benchmarks/perf-harness/measure.ps1` or the capture
  queue (`request-capture.ps1`), one at a time.
- Scenarios that use synthetic input only (the gui_driver control plane) need no screen lock: run several at once, each
  in an isolated instance of one build, with `docs/benchmarks/perf-harness/instances.py` (`parallel --count N
  --scenarios a,b`, or `start`/`run`/`ctl`/`stop --instance N`; see its docstring). Run `parallel` under the guard;
  run `start` directly, not under run-guarded.ps1: its keeper process is the instance's guard (error mode, dialogs,
  TTL), and the guard would kill the keeper when `start` returns.

## Live mode

- After a live edit (`scripts/run.py --live`), run `python scripts/live-status.py` instead of guessing from
  `live.hl.live.patch.json`: that file changes only on success, while the status names a failed build's errors or a
  patch the app refused (exit 1). It reads `live.hl.watch-events.jsonl`, which the watcher writes.

## Testing (keep loops fast)

Never run the full `scripts/test-windows.ps1` / `scripts/test.sh` integration suite mid-loop unless the user explicitly
asks for a full run: the 14 slow multi-process integration drivers (`exohost`, `terminal-hosts`, `workspace-terminals`,
`machine-remote`, fake agent CLIs, etc.) dominate wall time.

- **Build only what changed (wrap with `run-guarded.ps1` on Windows):** `python scripts/build.py --only agent`, `--only exohost`, `--only graphical`, or a
  comma-separated subset (`--only agent,exohost`).
- **Run specific suites:**
  - Windows: `pwsh -NoProfile -File scripts/test-windows.ps1 -Only suite1,suite2` or `-Filter <substring>` (use `-List`
    to see suite names and `[slow]` tags).
  - POSIX: `./scripts/test.sh --only suite1,suite2` or `--filter <substring>` (`--list` to inspect).
- **Run the fast unit/UI tier only:**
  - Windows: `pwsh -NoProfile -File scripts/test-windows.ps1 -Fast`
  - POSIX: `./scripts/test.sh --fast`
- **Scope inside slow drivers (wrap with `run-guarded.ps1` on Windows when invoking directly):**
  - `pwsh -NoProfile -File docs/benchmarks/perf-harness/run-guarded.ps1 -TimeoutSeconds 120 -Exe python "-ArgLine:scripts/test-exohost.py --skip-unit --filter <substring>"` runs matching subtests without re-running `exohost-unit`.
- **Keep `session-chat-ui` in mind:** it already runs `StatusBarTestMain`, `SidebarLayoutTestMain`,
  `ButtonThemeTestMain`, `CodexMarkdownLayoutMain`, and `SessionProjectionTestMain` together.
