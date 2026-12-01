# Where Exosuit still uses stock Haxe

2026-11-30. This inventory covers exosuit `main` at 46733bf8, whose code outside `docs/benchmarks` is the same as at 99eec6a2,
and the haxeon submodule pinned at ebd0e0f0d (2026-11-28). It was rebuilt from the code; the 11-11 audit was lost. Paths
starting `haxeon/` are in the submodule. Every other path is in exosuit.

"Stock Haxe" means the pinned Haxe 4.3.7 binary at `haxeon/.tools/haxe/haxe(.exe)`, which `haxeon/cmake/Bootstrap.cmake:5,66-102`
downloads, together with `common.hxml`, `haxe --run` and `haxe -hl`. Haxeon's own compiler is either the committed
`haxeon/bootstrap/compiler.hl` or a build of the compiler's sources that Haxeon made itself (`haxeon-aot`, or a
self-hosting stage).

Update 2026-12-01 (haxeon `86f47e1cf`): on Windows the CLI bytecode (A2) is now built by `bootstrap/compiler.hl`; the
`windows-msvc` preset sets `HAXEON_SELF_HOSTED_CLI=ON`.

Update 2026-12-01 (haxeon `3c06a9899`, exosuit `f39f1c5b`): the resident compiler worker (A3) is built by
`bootstrap/compiler.hl` too, on every platform, and on Windows the bootstrap no longer downloads the pinned Haxe (A1). A
fresh Windows clone builds with `scripts/build-windows.ps1` and has no `haxeon/.tools/haxe` afterwards. The pinned Haxe is
fetched on demand, for the uses below that still run it, with `cmake -DHAXEON_BOOTSTRAP_STEP=haxe -P haxeon/cmake/Bootstrap.cmake`
(or the whole bootstrap with `-DHAXEON_BOOTSTRAP_HAXE=ON`, or the environment variable `HAXEON_BOOTSTRAP_HAXE=1`). See "The
Windows default path without stock Haxe" below.

Update 2026-12-01 (haxeon `0903a9056`, exosuit `0e640398`): `ToolArtifacts` builds a plain entry point (no extra class paths or
defines), which includes the language server `LspMain` (A4), with the self-hosted compiler, and `scripts/devtools.py` builds
the profiler bridge (C3) with it. After that, no run-time use of stock Haxe is left on the Windows default path. What remains
on Windows is tests, dev tools that pass extra class paths, fallbacks, and Haxeon's own CI (B5).

The main point: Exosuit's own code is never compiled by stock Haxe. Haxeon's compiler compiles every Exosuit module. As
first written, this inventory found that in a default checkout stock Haxe built that compiler (the resident worker's
bytecode, the CLI's bytecode and the language server's bytecode), so a cold build could not finish without it. On Windows
that is no longer so (see the updates above). On Linux and macOS the CLI bytecode (A2) and the bootstrap download (A1) still
use stock Haxe.

## The bootstrap compiler is stale

- The last refresh of `haxeon/bootstrap/compiler.hl` was 83637c1b2, 2026-11-23 09:55 UTC, "Refresh the bootstrap compiler,
  which now knows the null-safety flag". The two refreshes before it were 0e5cbf0b6 (11-22) and d1b7cbf6b (11-17).
- From 83637c1b2 to ebd0e0f0d, 110 commits touch `haxeon/src/compiler` (107 of them are not merges), 134 touch `haxeon/src`,
  and 286 commits landed in all (`git rev-list --count 83637c1b2..HEAD -- src/compiler`). The "~110 compiler commits behind"
  figure in the task is correct.
- One flag shows the drift. The current CLI can pass `--script-module=` (`haxeon/src/compiler/CompileOptions.hx:206`,
  added in 5084ec2b4 on 11-23, after the refresh). That string does not occur in `bootstrap/compiler.hl`. `--stdlib` does
  not occur either; `CompilerProvider.hx:107-109` leaves it out on purpose for a self-hosted compile. The Android flags
  (`--baseline-output`, `--entry-id-output`), `--live` and `--null-safety` do occur in the bytecode.
- Refreshing the bootstrap compiler needs stock Haxe too: the seed is built with `haxe --run` (see C8).

## Summary

| # | Use | Where | When it happens | Haxeon-built path that exists today |
|---|---|---|---|---|
| **On the default cold build and run path** | | | | |
| A1 | Download the pinned Haxe; treat it as a required tool | `haxeon/cmake/Bootstrap.cmake:117-124,219-225` | **Windows: no longer** (only with `-DHAXEON_BOOTSTRAP_HAXE=ON`, or the `haxe` step alone). Linux and macOS: every cold build | Windows: done. `haxeon doctor` reports it as optional; `toolchain_repair.py` no longer counts it |
| A2 | Compile the CLI bytecode `haxeon-cli.hl` with `haxe common.hxml -main tools.HaxeonCli -hl` | `haxeon/CMakeLists.txt:404-490` (stock command at 470) | **Windows: no longer** (the `windows-msvc` preset builds it with `bootstrap/compiler.hl`, `:458`). Linux and macOS: every cold native build, and whenever a file under `haxeon/src` or `haxeon/lib` changes | `HAXEON_SELF_HOSTED_CLI=ON` (default on Windows); `haxeon-aot`, which the launcher prefers |
| A3 | Compile the resident compiler worker's bytecode | `haxeon/src/build/execution/CompilerClient.hx:307-355`, `haxeon/src/build/CompilerSources.hx:39-75` | **No longer with stock Haxe** (all platforms): `bootstrap/compiler.hl` builds it. Stock Haxe only when a checkout has no `bootstrap/compiler.hl` | Done |
| A4 | Compile the language server `LspMain` | `src/config/LanguageServerCommand.hx:56-64` leads to `haxeon/src/tools/HaxeonCli.hx` (`languageServer`, `runCompilerRole`), then `haxeon/src/tools/dev/ToolArtifacts.hx` (`resolve`, `build`, `buildSelfHosted`) | **No longer with stock Haxe** (all platforms): a plain request is built by the self-hosted compiler (haxeon `0903a9056`). Stock Haxe only for a request with extra class paths or defines. The first `haxeon lsp` after each change to the sources builds it; cached as `haxeon/out/tools/LspMain-<key>.hl` | Done |
| **Tests** | | | | |
| B1 | The Wasm RPC test gets the compiler through `dev tool-path compiler.tools.HaxeonCompiler` | `scripts/test-workspace-rpc-wasm.sh:6-7,16` and `haxeon/scripts/lib/haxeon-compiler.sh:19-23` | When that suite runs | `HAXEON_COMPILER_HL` may point at any compiler. `bootstrap/compiler.hl` would work |
| B2 | The LSP smoke test runs `haxeon lsp` (as in A4) | `scripts/test-haxeon-lsp.sh:9-15` | When that test runs (`scripts/ci.sh:14`) | As in A4 |
| B3 | Haxeon's own suites, which `scripts/ci.sh:11` runs | `haxeon/src/tools/dev/SuiteRunner.hx:154-160,301`; `haxeon/src/tools/dev/TestDriverCommand.hx:28-35`; `haxeon/tests/driver/TestRunner.hx:480-486`; `haxeon/tests/suites.txt:79`; about 74 scripts under `haxeon/tests/{integration,wasm,aot,differential}` | Whenever `ci.sh` or Haxeon's `scripts/test.sh` runs | Partial. Five tool pins can be set by hand |
| B4 | A test of `toolchain_repair.py`: a missing `haxe` is not counted, a missing ccache is repaired (on a fixture root) | `scripts/test-toolchain-repair.py` | When that test runs | Done: it no longer needs stock Haxe |
| B5 | Haxeon's GitHub CI calls the pinned Haxe directly; on Windows the job must set `HAXEON_BOOTSTRAP_HAXE=1` for the bootstrap to fetch it | `haxeon/.github/workflows/ci.yml:95,126,133,159,165`; `haxeon/.github/workflows/aot-msvc.yml:48` | Haxeon CI (exosuit has no CI configuration) | `ci.yml:137-147` already runs one diagnostic step through `haxeon.ps1` |
| **Dev tools and fallbacks** | | | | |
| C1 | Interpret the compiler with `haxe --run compiler.tools.HaxeonCompiler` | `haxeon/src/build/execution/CompilerClient.hx:335-345`, reached from `:72-74`, `:201-203`, `:382-383` and `:407-409` | Fallback only. On Windows this is the only fallback | A current `haxeon-aot` is used before it (`:378-381`) |
| C2 | A one-shot HashLink build of the compiler with `haxe -hl` | `haxeon/src/build/execution/CompilerClient.hx:374-412` | Fallback, Linux and macOS only, when no worker is available | As in C1 |
| C3 | The DevTools profiler bridge. **No longer stock Haxe** (exosuit `0e640398`): `build_bridge` runs `hl bootstrap/compiler.hl --entry=ProfilerBridge ...` | `scripts/devtools.py` (`build_bridge`), started by the app at `graphical/src/app/GraphicalMain.hx:271-286` | Each time DevTools opens with a profiler port, which `devtools.py --launch-exosuit` sets. Not cached | Done |
| C4 | The browser build gets the compiler through `dev tool-path` | `web/build.sh:78-85` | Web builds | `bootstrap/compiler.hl` would work (Haxeon's `packages/ui/tools/showcase-wasm.sh:9` already uses it) |
| C5 | `haxeon ffi audit` regenerates the `.hxi` files and builds `FfiAuditMain` with stock Haxe | `native-packages/{noise,oniguruma,processes,sqlite,terminal}/tools/update-hxi.sh:15`, `native-packages/{noise,oniguruma,terminal}/tools/generate-wasm-hxi.sh:14`, `scripts/update-plugin-host-bindings.sh:15`, `web/audit-gpu-hxi.sh:12`, `web/generate-wasm-hxi.sh:42` | Only when bindings are regenerated, and in the web build | A current `haxeon-aot ffi-audit` |
| C6 | The stable snapshot and the Linux release copy `LspMain` from `dev tool-path` | `scripts/stable.py:149-160,206`; `scripts/stage-runtime.sh:33-34` (from `scripts/package-release.sh:42`); `haxeon/src/tools/dev/ReleasePackage.hx:70-74` | When a snapshot or a release is made | As in A4 |
| C7 | `haxeon dev aot` compiles C with a stock-built compiler | `haxeon/src/tools/dev/AotBuild.hx:33-37,50-59` | On request | Could use `bootstrap/compiler.hl` |
| C8 | Bootstrap refresh and the self-hosting check seed with `haxe --run` | `haxeon/src/build/HaxeonBuild.hx:82-84,221-222`; `haxeon/src/tools/dev/DevCommand.hx:171-185`; `haxeon/scripts/bootstrap-compiler.sh:4,18`; `haxeon/scripts/check-self-hosting.hx:23-26,44-46` | When the bootstrap is refreshed and when the merge gate runs | `bootstrap-self` (`HaxeonBuild.hx:70-79`) only checks the result; it does not refresh |
| C9 | `haxeon lint`, `dev format` and Haxeon's pre-push hook build `LintMain` with stock Haxe | `haxeon/src/tools/HaxeonCli.hx:205,774-786`; `haxeon/scripts/hooks/pre-push:31,40-41` | Formatting and pushes in the haxeon repo | A current `haxeon-aot lint` |

Counts: 4 on the default path when this was written. Now A3 and A4 are done everywhere and A1 and A2 on Windows; on Linux
and macOS A1 and A2 are left. 5 in tests, 9 in dev tools and fallbacks (C3 is done).

## The Windows default path without stock Haxe

Since haxeon `3c06a9899` the default Windows path (`scripts/build-windows.ps1` → `Bootstrap.cmake` → the `windows-msvc` build
→ `scripts/build.py`) needs no pinned Haxe:

- **A2:** the CLI is built by `bootstrap/compiler.hl` (`HAXEON_SELF_HOSTED_CLI`, since `86f47e1cf`).
- **A3:** `build.py` still leaves `HAXEON_SELF_HOSTED` at `0`, so each project compile goes through the resident worker. Its
  bytecode is now built by `CompilerClient.ensureArtifact` with `hl bootstrap/compiler.hl --build-mode=release
  --entry=compiler.tools.CompilerServer --root=src --root=stdlib --root=lib/haxeon-io --sources-file=...`, run in the
  checkout, the same command as the CLI rule (`CompilerSources.selfHostedArguments`). The one-shot compiler
  (`compiler.tools.HaxeonCompiler`) is built the same way, so Windows now has the HashLink one-shot fallback too. A checkout's
  compile action names the VM instead of `haxe.exe`, and `bootstrap/compiler.hl` is an input of the action and of the worker's
  version (`compiler-session-v11`), so a refreshed bootstrap builds a new worker.
- **A1:** `Bootstrap.cmake` downloads Haxe on Windows only when asked (`HAXEON_BOOTSTRAP_HAXE`); `haxeon doctor` requires
  `bootstrap/compiler.hl` and reports the pinned Haxe as optional; `scripts/toolchain_repair.py` no longer counts a missing
  `haxe.exe`, so `run.py` does not run the bootstrap for it.
- `scripts/haxeon_cli.py` lists the self-hosted rule's inputs (`bootstrap/compiler.hl`, `stdlib`, `lib/haxeon-io`).

Checked in a fresh clone with empty caches: `build-windows.ps1` succeeded and left no `.tools/haxe`; `agent/terminal-host`
and `exohost` rebuilt twice after edits in the same resident worker; two `--patchable` compiles gave a patch
(`patchAvailable`, same module identity); and both projects' `main.hl` were byte-identical whether the worker was built by
`bootstrap/compiler.hl` (6.25 MB, about 6 s) or by stock Haxe (4.5 MB, about 10 s).

Still needing the pinned Haxe, fetched on demand with `cmake -DHAXEON_BOOTSTRAP_STEP=haxe -P haxeon/cmake/Bootstrap.cmake`:

- **A4 and C3 are done.** `haxeon lsp` builds `LspMain` through `ToolArtifacts.buildSelfHosted` with `bootstrap/compiler.hl`
  (haxeon `0903a9056`), so a fresh Windows clone has a language server without the pinned Haxe. `scripts/devtools.py`
  builds the profiler bridge the same way (exosuit `0e640398`). `ToolArtifacts` still calls the pinned Haxe, and fails with
  "Missing pinned Haxe compiler" without it, for a request with extra class paths or defines.
- **Haxeon's CI (B5)** is the one workflow that runs stock Haxe on Windows: `ci.yml` calls `./.tools/haxe/haxe.exe` at `:95`,
  `:126`, `:133`, `:159` and `:165`, and `aot-msvc.yml:48` does too. The bootstrap no longer downloads it there, so those jobs
  need `HAXEON_BOOTSTRAP_HAXE=1` in their environment (`Bootstrap.cmake:222` reads it). The shared setup step sets it:
  `haxeon/.github/actions/setup-host/action.yml:35` (haxeon `e31346c8c`), which both workflows use.
- Every other test, dev tool and fallback in B and C, including `haxeon lint` (C9) and the interpreted fallback (C1), which
  now runs only when the pinned Haxe is there.
- `scripts/test-toolchain-repair.py` checks that a missing `haxe` is not counted (B4).

## Details

### A1: the pinned Haxe is a hard prerequisite

Superseded on Windows by the section above. As it was: `scripts/build-windows.ps1:103` runs `cmake -P
haxeon/cmake/Bootstrap.cmake`. That script downloads and checks Haxe 4.3.7
(`Bootstrap.cmake:5,66-102`), runs the native preset (`:190-193`) and finally runs `haxe --version` (`:194`). On Windows,
`scripts/run.py:58-61` calls `toolchain_repair.ensure` before every run. That function counts a missing
`haxeon/.tools/haxe/haxe.exe` as broken (`scripts/toolchain_repair.py:20-21,42-43`) and runs the bootstrap again. In a
checkout, `haxeon doctor` reports the pinned Haxe as required (`haxeon/src/tools/HaxeonCli.hx:537-540`). Nothing here
compiles code. The pinned Haxe is required because A2 to A4 call it.

### A2: the CLI bytecode, `haxeon-cli.hl`

Since 2026-12-01 the `windows-msvc` preset sets `HAXEON_SELF_HOSTED_CLI=ON`: `haxeon/CMakeLists.txt:458` runs `hl
bootstrap/compiler.hl --build-mode=release --entry=tools.HaxeonCli --root=src --root=stdlib --root=lib/haxeon-io
--sources-file=...`, which depends on every `.hx` under `src/`, `stdlib/` and `lib/haxeon-io`, on `compiler.hl` and on `hl`.
It took 5.8 s, after `hl` links, where the stock compile took 12.0 s from the start of the build (warm ccache:
`haxeon-native` 11.7 s against 14.0 s). It needed the `sys.io.Process` fix in haxeon `6eceb06a1`
(docs/haxeon-compiler-bugs.md). The committed compiler must keep compiling the current CLI sources; the merge gate
(`check-self-hosting`) is what checks that. The rest of this section describes the stock rule, which Linux and macOS
still use.

`haxeon/CMakeLists.txt:407` sets `HAXEON_PINNED_HAXE` to `.tools/haxe/haxe`. When that file exists, the rule at `:469-472`
runs `haxe --cwd <haxeon> common.hxml -main tools.HaxeonCli -hl hashlink-staging/haxeon-cli.hl`. The rule depends on every
`.hx` file under `src/` and `lib/`, on `common.hxml` and on the Haxe binary. Without the pinned Haxe, no `haxeon` command is
built at all (`:429-431`). The rule runs:

- in the cold build (`scripts/build-windows.ps1:107-108`, and the native build inside `Bootstrap.cmake:190-193`);
- before Exosuit commands on Windows. `scripts/haxeon_cli.py:61-80` compares the CLI's timestamp with `common.hxml`,
  `haxe.exe` and every `.hx` file under `haxeon/src` and `haxeon/lib`, then runs `cmake --build --preset windows-msvc --target
  haxeon-command`. `build.py`, `run.py`, `devtools.py` and the Windows test runner (`scripts/test-windows.ps1:224`) all go
  through `run_cli`;
- before every launcher start on the other platforms (`haxeon/scripts/haxeon:16-17`) and in `haxeon.cmd`/`haxeon.ps1`
  (`haxeon/scripts/haxeon.ps1:14-19`);
- in the Android builds, which run `hl haxeon-cli.hl build --compiler-only` directly (`android/scripts/haxe-lib.ps1:34-38`,
  `android/scripts/build.sh:67`).

Correction to the 11-11 audit: the launchers no longer run `haxe --run tools.HaxeonCli`. `haxeon/scripts/haxeon.cmd:2` calls
`haxeon.ps1`, which runs `haxeon.exe` (`haxeon.ps1:27`). `haxeon.exe` is the VM, and it runs `haxeon-cli.hl`
(`haxeon/native/haxeon_main.c:3,18`), or `haxeon-aot cli` when that exists. So the CLI is now compiled bytecode, but stock Haxe
still compiles it. The comment at `haxeon/src/build/execution/CompilerClient.hx:69-70` still calls `scripts/haxeon.cmd` "the
interpreted CLI"; that comment is out of date.

Replacement: the self-hosting check already builds `tools.HaxeonCli` with Haxeon (`haxeon/scripts/check-self-hosting.hx:19-22`,
no known gaps). `haxeon-aot` already contains the CLI, and the launcher prefers it. The CMake rule could run `hl
bootstrap/compiler.hl --entry=tools.HaxeonCli ...` instead. This checkout has no `haxeon-aot`: none was found under
`haxeon/out`.

### A3: the resident compiler worker

Superseded by the section above: the worker is now built by `bootstrap/compiler.hl`. As it was:

`build.py` (`:19,50-55`) and `run.py` (`:53-56,89-93`) leave `HAXEON_SELF_HOSTED` at `0`, so `--self-hosted` is not passed.
In that case `CompilerProvider.action` sets `command` to `<checkout>/.tools/haxe/haxe` whenever the SDK is a checkout
(`haxeon/src/build/provider/CompilerProvider.hx:142-155`, line 146), and compiles through `CompilerClient.compile`
(`:178-181`). `CompilerClient.run` picks a worker version from a digest of the compiler's sources, the stdlib and the VM
(`CompilerClient.hx:28-37`). If no worker with that version is running and no `haxeon-aot` is current (`:87-91,104-105`), it builds
`<session dir>/<version>.hl` with `ensureArtifact` (`:106-108`). That runs `haxe -cp src -cp lib/haxeon-io -hl <tmp> -main
compiler.tools.CompilerServer` (`:303-323`). The session directory is `%LOCALAPPDATA%\haxeon\compiler`
(`:459-472`), which holds 10 such `.hl` files on this machine. This covers every project build in the chain: agent,
terminal host, exohost and graphical (`build.py`), `run.py` including `--live`, the live development host
(`haxeon/src/tools/LiveHostBuild.hx:47-50`, compiled as a project), the Android module, and every `haxeon`-kind suite
in `tests/suites.txt`.

What exists already: with `--self-hosted`, `CompilerProvider.hx:134-141` runs `hl haxeon/bootstrap/compiler.hl` instead. That
route has four limits:
- It runs with `ProcessRunner.run` (`:178`), so it has no resident worker, and every compile starts cold.
- It skips the live warm-up (`:164`) and the report style (`:161-162`).
- It leaves out `--stdlib` (`:107-109`).
- It uses a compiler 110 commits old (see above).

The Android scripts (`android/scripts/haxe-lib.ps1:38`, `android/scripts/build.sh:67`) and `web/build.sh` cannot use it at
all. The route that would remove stock Haxe without losing the worker is `haxeon-aot serve`, which `CompilerClient`
already prefers when it is current (`CompilerClient.hx:87-91,104-105`). But `haxeon-aot` is itself built by a stock-built compiler (C7).

### A4: the language server

Done since haxeon `0903a9056`: `ToolArtifacts.build` compiles a plain request with `buildSelfHosted`, the same command as the
CLI (`CompilerSources.selfHostedArguments`), and the key covers the compiler and the `src`, `stdlib` and `lib/haxeon-io` trees
instead of the Haxe binary. The rest of this section is how it was, with stock Haxe. The editor resolves the language server in `src/config/LanguageServerCommand.hx:9-20,53-64`. When no bundled `tools/haxeon-lsp`
exists, which is the case in a checkout, it runs `haxeon.exe lsp` on Windows or `haxeon/scripts/haxeon lsp` elsewhere.
`HaxeonCli.languageServer` (`haxeon/src/tools/HaxeonCli.hx:788-791`) calls `runCompilerRole("lsp", "LspMain", ...)`. If no
`haxeon-aot` is current (`:775-777`), that calls `ToolArtifacts.run` (`:781-785`). `ToolArtifacts.resolve`
(`haxeon/src/tools/dev/ToolArtifacts.hx:59-66`) builds `out/tools/LspMain-<key>.hl` with `haxe --cwd <haxeon> common.hxml
-main LspMain -hl <tmp>` (`:125-140`). The key covers the Haxe binary, `common.hxml`, every class-path file and Haxe's own
`std` (`:89-106`). So the first editor start after any compiler change runs stock Haxe. This checkout holds two such
builds (`haxeon/out/tools/LspMain-*.hl`), and exohost recognises them by name (`exohost/src/exohost/ExohostClassifier.hx:41-42`).

That replacement is what `0903a9056` did.

### B1: the Wasm RPC test

`scripts/test-workspace-rpc-wasm.sh:6` sets `haxe_bin`, but the script never uses it except to satisfy
`haxeon/scripts/lib/haxeon-compiler.sh:1`. The compile itself uses `HAXEON_COMPILER_HL`, which that library fills from
`haxeon dev tool-path compiler.tools.HaxeonCompiler` (`haxeon-compiler.sh:19-23`). That is a stock-Haxe build through
`ToolArtifacts` (`haxeon/src/tools/dev/DevCommand.hx:87`). Setting `HAXEON_COMPILER_HL=haxeon/bootstrap/compiler.hl` would
remove the stock build, provided the bootstrap understands every flag the test passes.

### B2: the LSP smoke test

When `HAXEON_LSP` is unset, `scripts/test-haxeon-lsp.sh:12-15` wraps `haxeon lsp`, which leads to A4. Its `--self-hosted`
switch (`:18-20`) affects only the fixture builds, not the server.

### B3: Haxeon's own suites, run from exosuit's `ci.sh`

`scripts/ci.sh:11` runs `haxeon/scripts/test.sh`, which is `haxeon dev test` (`haxeon/scripts/test.sh:26`). Within that run:
- `SuiteRunner` builds five tools with `ToolArtifacts` (stock `-hl`): `Main`, `CompilerServer`, `HaxeonCompiler`,
  `build.HaxeonBuild` and `tools.HaxeonCli` (`SuiteRunner.hx:154-160`). It also points suites at `test-cli-launcher.sh`, with
  the real Haxe as the fallback (`:301`, `haxeon/scripts/test-cli-launcher.sh:5,29`).
- `haxeon dev test-driver` builds the build tool and the compile server the same way (`TestDriverCommand.hx:28-35`).
  `HAXEON_TEST_INTERPRETED=1` switches to `haxe --run` (`:13,31-32`).
- The driver compiles each of its 47 `hxmlCase` tests (68 files under `haxeon/tests/hxml`) with stock `haxe <file>.hxml -hl`
  (`haxeon/tests/driver/TestRunner.hx:480-486`).
- `haxeon/tests/suites.txt:79` runs `.tools/haxe/haxe ... --run DriverTemporaryDirectoryMain`.
- About 74 scripts under `haxeon/tests/integration`, `tests/wasm`, `tests/aot` and `tests/differential` name the pinned Haxe.
  Some call it directly; others go through `haxeon_require_haxe`/`tool-path`.
- `haxeon/tests/differential/run.sh:71` compiles with stock Haxe on purpose, as the reference to compare against. That use
  should stay.

These tests belong to Haxeon, not to Exosuit. They concern Exosuit only because `ci.sh` runs them, and because the merge
gate (`check-self-hosting`) depends on them.

### B4: the toolchain repair test

`scripts/test-toolchain-repair.py:23-38` hides `haxe.exe` and checks that `run.py`'s repair notices and restores it. Since A1 went
away on Windows, it checks the opposite: a missing `haxe` is not counted, and a missing ccache still is.

### B5: Haxeon's CI

The Windows jobs in `haxeon/.github/workflows/ci.yml` run the bootstrap (`:95`), the runtime suites (`:126`) and the test
driver (`:133,159`) as `haxe common.hxml --run build.HaxeonBuild ...`. Line 132 says why: `haxeon.ps1 dev test-driver` ran
silent past the hour limit. `:165` exports `HAXEON_HAXE`. `aot-msvc.yml:48` builds the compiler with `haxe -hl`. Exosuit has
no CI configuration of its own; it has no `.github` directory.

Since the Windows bootstrap stopped fetching the pinned Haxe, these steps find no `.tools/haxe/haxe.exe` unless the job sets
`HAXEON_BOOTSTRAP_HAXE=1` (`Bootstrap.cmake:222`). That variable is the CI's stock-Haxe switch on Windows, and the
Windows setup step in `haxeon/.github/actions/setup-host/action.yml:35` sets it (haxeon `e31346c8c`).

### C1 and C2: the compile fallbacks

`CompilerClient.compile` (`CompilerClient.hx:335-345`) tries three things in order:
1. the worker;
2. `runOneShot`, which runs a current `haxeon-aot` (`:378-381`) or, on Linux and macOS, `hl` with a stock-built
   `HaxeonCompiler` bytecode (`:382-412`);
3. `haxe --run compiler.tools.HaxeonCompiler` with the compiler's class paths (`:340-344`).

On Windows, step 2 skips the HashLink build (`:382-383`), so any worker failure goes straight to the interpreter. The
failures that do this are `HAXEON_COMPILER_SERVER=0` (`:71-74`), a failed `ensureArtifact`, or a lost connection
(`:186-203`). The interpreted compile is several times slower (`:327-329`). Its only notice is "Compiler session
unavailable; using one-shot compilation" (`:201-202`).

### C3: the DevTools profiler bridge

The running app registers "Developer: Open DevTools" (`graphical/src/app/GraphicalMain.hx:271-286`), which starts
`scripts/devtools.py`. `--launch-exosuit` sets `EXOSUIT_DEVTOOLS_PROFILER_PORT` (`devtools.py:21-29`), so the app passes
`--profiler-port`. Then `devtools.py:37-44` runs `haxe --cwd <haxeon> common.hxml -cp devtools/bridge -main ProfilerBridge -hl
devtools/build/profiler.hl` every time, with no cache. This is the only place in exosuit's own scripts that calls the
Haxe binary directly. The DevTools UI itself is built as a Haxeon project (`devtools.py:46`, `devtools/haxeon.json`).

Done in exosuit `0e640398`: `build_bridge` (`devtools.py:13-30`) lists the sources of `src`, `stdlib`, `lib/haxeon-io` and
`devtools/bridge` and runs `hl bootstrap/compiler.hl --entry=ProfilerBridge ...`, as the CLI is built. The text above is how
it was.

### C4 and C5: web build and FFI bindings

`web/build.sh:79` gets the compiler with `haxeon dev tool-path compiler.tools.HaxeonCompiler` (stock `-hl`) and runs it on
`hl` (`:84-85`). `web/build.sh:52-61` and `web/generate-wasm-hxi.sh:28-42` run `haxeon ffi audit`. So do all the
`update-hxi.sh`/`generate-wasm-hxi.sh` scripts listed in the table. `ffi audit` is `runCompilerRole("ffi-audit",
"FfiAuditMain", ...)` (`HaxeonCli.hx:757-763`), which means a stock `-hl` build of `FfiAuditMain` unless `haxeon-aot` is
current. The build-time FFI import action (`haxeon/src/build/provider/FfiProvider.hx:18-58`) would also go through this
route, but no Exosuit or Haxeon package manifest declares `ffi.imports`. They all ship committed `.hxi` files. So the
default build never runs it.

### C6: stable snapshot and release

`scripts/stable.py:149-160` runs `haxeon.exe dev tool-path LspMain` and bundles the result as `haxeon/out/haxeon-lsp.hl`
(`:206`). `scripts/stage-runtime.sh:34` does the same for the Linux release (`packaging/haxeon-lsp:7` runs it). Haxeon's own
`haxeon dev package` ships `haxeon-compiler.hl`, which is a `ToolArtifacts` build of `tools.CompilerExecutable`
(`haxeon/src/tools/dev/ReleasePackage.hx:70-74`). That makes every compiler a release ships a stock-Haxe build. A release has no
pinned Haxe, so this is the one place where stock Haxe output reaches users.

### C7: `haxeon dev aot`

`AotBuild` gets the compiler as `ToolArtifacts.resolve({main: "compiler.tools.HaxeonCompiler"})` (`AotBuild.hx:33-37`). It
runs that compiler on `hl` to emit C for `tools.CompilerExecutable` (`:50-59`). `haxeon-aot` is therefore code Haxeon
generated, but the compiler that generated it was built by stock Haxe. Passing `bootstrap/compiler.hl` there, or the
previous `haxeon-aot`, would close the loop.

### C8: bootstrap refresh and the self-hosting gate

`haxeon dev bootstrap` runs `haxe common.hxml --run build.HaxeonBuild bootstrap` (`DevCommand.hx:171-185`; also
`scripts/bootstrap-compiler.sh:18`). That command builds a seed with `haxe --run compiler.tools.HaxeonCompiler`
(`HaxeonBuild.hx:82-84`), iterates until the stages converge, and copies the result over `bootstrap/compiler.hl` (`:85-95`).
`bootstrap-self` (`:70-79`) only checks that the committed compiler rebuilds itself; it never refreshes it. The merge gate
`check-self-hosting.hx` also seeds with the interpreter (`:44-46`). That is deliberate, since it "catches a change that the
sources can no longer be built with" (`:6-8`). Once it has a seed, it builds all ten entry points with Haxeon and records no
gaps (`:19-22`).

### C9: lint, format and the pre-push hook

`haxeon lint` calls `runCompilerRole("lint", "LintMain", ...)` (`HaxeonCli.hx:205`), which means a stock `-hl` build unless
`haxeon-aot` is current. Haxeon's `pre-push` runs `dev format --check` (`haxeon/scripts/hooks/pre-push:31`), which runs lint,
and `test-self-build.sh` when compiler sources change (`:40-41`). These run only inside the haxeon repository.

### Checked and not counted

- `haxeon build.hxml` and other Haxe command lines given to the CLI are parsed by Haxeon itself (`haxeon/src/tools/HaxeArguments.hx`,
  `HaxeonCli.hx:1319-1364`), not passed to stock Haxe.
- Haxelib packages are unpacked with `tar`/`unzip`. The `haxelib` tool never runs (`haxeon/src/project/HaxelibSourceAcquirer.hx:45-47`).
- The `.hxml` dependency in `haxeon/packages/ui/CMakeLists.txt:734` and the `NKUI_HAXEON_HAXE_BIN` rules at `:556-560` are
  in non-default targets of Haxeon's UI showcase. Exosuit's native-package builds do not build them.
- The live development host is built as a Haxeon project (`LiveHostBuild.hx:28-51`); it inherits A3 and nothing else.
- `docs/benchmarks/build-report/cold-e2e.ps1:107` sets `HAXEON_SELF_HOSTED=1`, but it builds through `build-windows.ps1`. That
  run therefore still compiles `haxeon-cli.hl` with stock Haxe (A2), and its language server would still be A4.

## What replacing it would take, in order

1. **Refresh `bootstrap/compiler.hl` and keep it current.** It is 110 compiler commits behind, and it lacks `--stdlib` and
   `--script-module`. Every step below uses it as the compiler that does not need stock Haxe. A refresh still needs the
   stock seed (C8), which is acceptable for now. Later, a refresh could seed from the previous `compiler.hl` and keep the
   interpreter seed only in `check-self-hosting`.
2. **Make `ToolArtifacts.build` compile with Haxeon.** Done for plain requests 2026-12-01 (haxeon `0903a9056`). It was one function (`ToolArtifacts.hx:125-150`, Haxe called at `:141`). It could run `hl
   <compiler> --entry=<main> --root=src --root=lib/haxeon-io --build-mode=<tool mode> ...`, the way `check-self-hosting.hx`
   builds its entry points. The compiler would be the bootstrap, or a cached self-built stage. That one change covers A4,
   B1 to B3 (mostly), C4 to C7 and C9, because all of them go through `ToolArtifacts`/`tool-path`/`runCompilerRole`.
3. **Make the worker artifact compile with Haxeon.** Done 2026-12-01 (haxeon `3c06a9899`): `ensureArtifact` builds with
   `bootstrap/compiler.hl`, and Windows uses the HashLink one-shot. The interpreted fallback (C1) remains, used only when the
   pinned Haxe is present.
4. **Replace the CMake rule for `haxeon-cli.hl`.** Done for Windows on 2026-12-01 (`HAXEON_SELF_HOSTED_CLI`, on in the
   `windows-msvc` preset); Linux and macOS still use the stock rule. `CMakeLists.txt:469-472` should run `hl bootstrap/compiler.hl
   --entry=tools.HaxeonCli ...`, or a stage built from it. The `if(EXISTS HAXEON_PINNED_HAXE)` guard (`:387`) should go. Then
   update the inputs in `scripts/haxeon_cli.py:62-67`, which name `haxe.exe`. After this, a cold build needs no stock Haxe.
5. **Remove the direct call in exosuit.** Done 2026-12-01 (exosuit `0e640398`): `scripts/devtools.py` builds the bridge with `bootstrap/compiler.hl`.
6. **Drop the prerequisite.** Done on Windows 2026-12-01: `Bootstrap.cmake` skips the download, `toolchain_repair.py` and
   its test no longer count Haxe, and `haxeon doctor` requires the bootstrap compiler. In Haxeon,
   move the test driver's `hxmlCase` compiles (`TestRunner.hx:480-486`), the CI steps (B5) and the integration scripts to the
   Haxeon compiler. Keep stock Haxe only as the differential oracle (`tests/differential/run.sh:71`) and the
   `check-self-hosting` seed, and download it only for those.

Steps 2 to 4 are in haxeon. Exosuit has done step 5 and needs only the clean-up in step 6. `HAXEON_SELF_HOSTED` could then be
dropped from `build.py`, `run.py`, the test scripts and the suites, because every path would be self-hosted.
