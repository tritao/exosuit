#!/usr/bin/env python3
"""Select the browser application graph without desktop-only implementations."""
import json
from pathlib import Path

root = Path(__file__).resolve().parents[1]
excluded = {"NativeDesktopServices.hx", "plugin/DynamicPlugin.hx",
            "plugin/DynamicHostRouter.hx", "plugin/DynamicHostRegistration.hx",
            "plugin/DynamicCompileCompletion.hx", "plugin/NativeSourcePluginLoader.hx"}
sources = ["src/app/WebMain.hx"]
for directory in ("src", "graphical/src"):
    # Sorted by path segments, case-sensitively, as on POSIX: the same order on every platform.
    for source in sorted((root / directory).rglob("*.hx"), key=lambda path: path.relative_to(root).parts):
        relative = source.relative_to(root / directory).as_posix()
        if relative.startswith("app/") or relative in excluded:
            continue
        sources.append("../" + source.relative_to(root).as_posix())
# LanguageServerCommand resolves the checkout's VM through Haxeon's HashLinkPath, which lives with the compiler's sources.
sources += ["../haxeon/src/build/HashLinkPath.hx", "../haxeon/src/compiler/core/InternalError.hx"]
deps = {
    "haxeon-credentials": "../haxeon/packages/credentials",
    "haxeon-editor": "../haxeon/packages/editor",
    "haxeon-http": "../haxeon/packages/http",
    "haxeon-platform": "../haxeon/packages/platform",
    "haxeon-ui": "../haxeon/packages/ui",
    "noisekit": "../native-packages/noise",
    "terminalkit": "../native-packages/terminal",
    "terminalsession": "../native-packages/terminal/session",
    "textmateregex": "../native-packages/oniguruma",
}
lines = [
    'version = 1',
    'compat = ["haxe"]',
    'entry = "app.WebMain"',
    'sourceRoots = ["src", "../src", "../graphical/src", "../haxeon/src"]',
    'scopeSourceRoots = false',
    'sources = [' + ', '.join(json.dumps(s) for s in sources) + ']',
    'target = "wasm32"',
    'nullSafety = "off"',
    'outputDir = "build"',
    '',
    '[package]',
    'name = "exosuit-web"',
    '',
    '[dependencies]',
    *(f'{name} = {{ path = {json.dumps(path)} }}' for name, path in deps.items()),
    '',
]
(root / "web/haxeon.toml").write_text("\n".join(lines))
