# Getting started

## Prerequisites

Initialize the root `haxeon/` submodule with `git submodule update --init --recursive`.
UI, editor, platform, and GPU packages live inside that checkout, together with
its NativeKit submodule. `HAXEON_ROOT` can select a different compiler checkout;
package manifests use the pinned submodule sources.

Linux x86-64 requires the NativeKit development dependencies, including
Fontconfig/FreeType, OpenGL, GTK 3, WebKitGTK 4.1 and OpenSSL 3, plus CMake and
Haxeon's provisioned compiler/runtime tools. Building also
requires `libsecret-1-dev` for NativeKit's credential-store module. exohost's remote
access keeps the machine's keys in the current user's Secret Service. `release.lock`
records the inputs qualified by the standalone release gate.

## Build and run

Build the graphical application:

```sh
python scripts/build.py
```

Run the application:

```sh
python scripts/run.py [project-directory] [file ...]
```

On Linux, the launcher enables native crash core dumps up to the inherited hard
limit. With systemd-coredump, inspect them with `coredumpctl list` and
`coredumpctl debug <PID>`. Caught application errors that shut down normally
do not produce a core dump.

For example:

```sh
python scripts/run.py .
python scripts/run.py . src/app/Main.hx
```

To pass additional arguments, append them:

```sh
python scripts/run.py --smoke-frames=60 --capture-dir=/tmp myfile.txt
```

## Development

For iterative development, rebuild and rerun:

```sh
python scripts/build.py && python scripts/run.py
```

To rebuild on every save instead, run with `--watch` (relaunches the app) or `--live` (patches Haxe edits into
the running app):

```sh
python scripts/run.py --live
```

These are Exosuit launcher options. With Haxeon's CLI directly, `run.py --live` corresponds to `haxeon run --watch`,
and `run.py --watch` to `haxeon run --watch --restart`. Haxeon's CLI no longer accepts `--live`.

An edit live mode cannot patch (a new runtime native, a changed field type) reloads the app with its saved state,
and the console says why. To catch reloads an edit should not need, run with `--strict-live`: it refuses such an
edit with a banner naming the cause and keeps the app on its running revision.

The watcher also writes what it does with each edit to `graphical/build/host/live.hl.watch-events.jsonl` (one JSON
event per line), and the editor follows it: **Build Output** gets a "Live build" entry with the compiler's lines
(`path:line:` ones open the file), the errors go to **Problems** until the next successful build, and a failed build or
a patch the app refused raises a notification with a Show output action. From a terminal:

```sh
python scripts/live-status.py              # the last rebuild: state, revision, errors; exits 1 after a failure
python scripts/live-status.py --history 20 # the last 20 events too
```

> **Warning: a watch or live session keeps the Haxeon compiler it started with.** If you change Haxeon's own
> compiler (`haxeon/src`, `haxeon/stdlib`) while the session runs, later rebuilds still use the old compiler and
> nothing reports it. **Restart `run.py` after changing the compiler** before judging whether the change worked.
> The session logs the compiler it picked once, at startup:
> `haxeon: compiler worker version <hash> (kept for this watch session)`. See [Live patching](../haxeon/docs/reference/LIVE_PATCHING.md).

## Headless tests (no UI, no window)

The test suite exercises the headless core (`haxeon.json`, entry `app.Main`)
and a suite of headless test projects under `tests/*/`:

```sh
./scripts/test.sh
```

This runs 11 test projects plus a headless platform ABI check, covering
document persistence, editor operations, language services, plugins, and
workspace operations.

## Build manifest structure

The project uses **two separate build manifests** for practical reasons:

- **`haxeon.json`** — headless core (entry `app.Main`), provides the editor's
  model layer, document/session management, platform ABI, workspace, and
  command infrastructure. No UIKit dependencies; used by headless tests.
- **`graphical/haxeon.json`** — graphical layer (entry `app.GraphicalMain`),
  depends on UIKit and NativeKit for the shell, docking workspace, text editor
  widget, and file dialogs. Linked through `uikit-native`, which builds UIKit's
  native GPU toolkit.

This split avoids requiring every headless test to build and link UIKit's full
GPU stack (harfbuzz, websockets, sokol, skribidi, nanovg). The core manifest
remained focused on model and behavior testing; the graphical layer is entirely
opt-in.

See [0002-nativekit-uikit-host](architecture/0002-nativekit-uikit-host.md) for
architecture details and migration notes.

## Configuration and plugins

See [configuration](configuration.md) for user/project layers and portable mode,
[build tasks](build-tasks.md) for deliberate project processes, and
[plugin development](plugin-development.md) for built-in plugin support.
Relative font paths in settings resolve beside the settings file; built-in font
paths resolve beside the installed executable.

**Note:** Dynamic plugin compilation (loading user-authored .hx plugins at
runtime) is currently stubbed and requires Haxeon's compiler/runtime packages
as manifest dependencies.
