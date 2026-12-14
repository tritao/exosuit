"""Run the Haxeon CLI with the toolchain for the current platform."""

from __future__ import annotations

import hashlib
import json
import os
import subprocess
from pathlib import Path
import sys

import haxeon_paths


def run_cli(
    project_root: Path,
    arguments: list[str],
    environment_overrides: dict[str, str] | None = None,
) -> int:
    command, environment = cli_command(project_root, arguments, environment_overrides)
    return subprocess.run(command, env=environment, check=False).returncode


def cli_command(
    project_root: Path,
    arguments: list[str],
    environment_overrides: dict[str, str] | None = None,
    msvc: bool = True,
) -> tuple[list[str], dict[str, str]]:
    """The command line and environment that run the Haxeon CLI with `arguments`. On Windows it first brings the CLI's
    bytecode up to date, as scripts/haxeon does on POSIX each time it starts."""
    haxeon_root = Path(
        os.environ.get("HAXEON_ROOT") or str(project_root / "haxeon")
    ).expanduser().resolve(strict=True)
    if not haxeon_root.is_dir():
        raise RuntimeError(f"Haxeon checkout is not a directory: {haxeon_root}")

    environment = os.environ.copy()
    environment["HAXEON_ROOT"] = str(haxeon_root)
    environment["HAXEON_HOME"] = str(haxeon_root)
    # The CLI run as `hl haxeon-cli.hl` finds its SDK from this, as the haxeon launcher tells it.
    environment["HAXEON_SDK"] = str(haxeon_root / "out" / "sdk")
    if environment_overrides:
        environment.update(environment_overrides)

    haxeon_bin = os.environ.get("HAXEON_BIN")
    if haxeon_bin:
        return [haxeon_bin, *arguments], environment

    if os.name != "nt":
        haxeon_script = haxeon_root / "scripts" / "haxeon"
        return [str(haxeon_script), *arguments], environment

    # On Windows hl.exe runs the CLI's bytecode from the VM directory: the command line keeps `hl.exe ... haxeon-cli.hl`,
    # which exohost classifies, and HAXEON_HOME stays the caller's (haxeon.exe would overwrite it with its build checkout).
    hashlink = haxeon_paths.hl(haxeon_root)
    cli = haxeon_paths.cli(haxeon_root)
    if not hashlink.is_file() or not cli.is_file():
        raise RuntimeError(
            f"The Haxeon VM is not built ({hashlink if not hashlink.is_file() else cli} is missing); "
            "run scripts/build-windows.ps1"
        )
    # As scripts/haxeon does on POSIX, bring the CLI's bytecode up to date with its sources first (the inputs its CMake rule
    # names: the self-hosted compiler and the sources it reads, as haxeon/CMakeLists.txt lists them for HAXEON_SELF_HOSTED_CLI).
    built = cli.stat().st_mtime_ns
    inputs = [
        haxeon_root / "bootstrap" / "compiler.hl",
        hashlink,
        *(haxeon_root / "src").rglob("*.hx"),
        *(haxeon_root / "stdlib").rglob("*.hx"),
        *(haxeon_root / "lib" / "portable").rglob("*.hx"),
    ]
    if any(source.is_file() and source.stat().st_mtime_ns > built for source in inputs):
        build = subprocess.run(
            ["cmake", "--build", "--preset", "windows-msvc", "--target", "haxeon-command"],
            cwd=haxeon_root,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            check=False,
        )
        if build.returncode != 0:
            raise RuntimeError(
                f"{build.stdout}Rebuilding the Haxeon CLI ({cli}) failed; run scripts/build-windows.ps1"
            )
    _prepend_vm(environment, haxeon_root)
    if msvc:
        with_msvc_environment(environment)
    # Match haxeon.exe's terminal detection so CLI/diagnostic colors work when launched via hl.exe haxeon-cli.hl.
    environment.setdefault("HAXEON_STDOUT_TERMINAL", "1" if sys.stdout.isatty() else "0")
    environment.setdefault("HAXEON_STDERR_TERMINAL", "1" if sys.stderr.isatty() else "0")
    return [str(hashlink), str(cli), *arguments], environment


def with_msvc_environment(environment: dict[str, str]) -> None:
    """Adds the cached MSVC environment (msvc_environment) to an environment cli_command made. For the CLI process only: a
    program the CLI's caller launches itself (run.py's app) gets cli_command(..., msvc=False)'s environment, so the
    terminals, agents and language servers it starts do not inherit the developer prompt's PATH and variables."""
    msvc_environment(environment, Path(environment["HAXEON_ROOT"]) / "out" / "msvc-environment")


def _prepend_vm(environment: dict[str, str], haxeon_root: Path) -> None:
    environment["PATH"] = ";".join(
        [str(haxeon_paths.hl(haxeon_root).parent), str(haxeon_root / "out"), environment.get("PATH", "")]
    )


def prepare_msvc_environment(project_root: Path) -> None:
    """Fills the MSVC environment cache for the environment cli_command will give the CLI from this process's environment,
    without needing the VM or the CLI: scripts/build-windows.ps1 runs this beside the bootstrap, so the app builds and the
    first scripts/run.py after them find it."""
    haxeon_root = Path(os.environ.get("HAXEON_ROOT") or str(project_root / "haxeon")).expanduser().resolve()
    if os.environ.get("HAXEON_BIN") or os.name != "nt":
        return
    environment = os.environ.copy()
    _prepend_vm(environment, haxeon_root)
    msvc_environment(environment, haxeon_root / "out" / "msvc-environment")


# What vcvarsall reads besides the Visual Studio install: the variables a run of it in `environment` depends on.
_MSVC_INPUTS = ("PATH", "INCLUDE", "LIB", "LIBPATH", "EXTERNAL_INCLUDE", "PLATFORM", "VSINSTALLDIR", "VCINSTALLDIR",
                "VCTOOLSVERSION", "VSCMD_VER", "VSCMD_ARG_TGT_ARCH", "VSCMD_ARG_HOST_ARCH", "WINDOWSSDKDIR",
                "WINDOWSSDKVERSION", "UCRTVERSION", "PROCESSOR_ARCHITECTURE", "PROCESSOR_ARCHITEW6432")


def msvc_environment(environment: dict[str, str], cache: Path) -> None:
    """Puts the x64 MSVC developer environment into `environment` (a copy of os.environ the CLI will run with), as
    Haxeon's MsvcEnvironment would load it inside the CLI: the newest Visual Studio with the x64 C++ tools (vswhere), its
    `vcvarsall.bat x64`, every variable that changes copied over. Haxeon then finds the environment active and keeps it.

    Loading it costs each CLI start 1.4-1.9 s (2026-12-06, a no-op app build: 3.1 s with, 1.4 s without). The variables
    vcvarsall changes are kept in `cache`, keyed by the install, its vcvarsall.bat, the Windows SDKs installed and the variables vcvarsall reads, so
    the same environment comes back from a later start at the cost of a file read. The result is the same as Haxeon's own
    load from this environment, so actions fingerprinted with PATH, INCLUDE and LIB (haxeon ActionFingerprint) match
    whichever of the two loaded it. Nothing happens off Windows, inside a developer prompt for x64, or without vswhere."""
    if os.name != "nt":
        return
    upper = {name.upper(): value for name, value in environment.items()}
    if (upper.get("VCINSTALLDIR") and upper.get("VSCMD_ARG_TGT_ARCH", "").lower() == "x64"
            and upper.get("VSCMD_ARG_HOST_ARCH", "").lower() == "x64"):
        return
    programs = upper.get("PROGRAMFILES(X86)")
    vswhere = Path(programs) / "Microsoft Visual Studio" / "Installer" / "vswhere.exe" if programs else None
    if vswhere is None or not vswhere.is_file():
        return
    try:
        install = subprocess.run([str(vswhere), "-latest", "-products", "*", "-requires",
                                  "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-property", "installationPath"],
                                 capture_output=True, text=True, timeout=30, check=False).stdout.strip().splitlines()
    except (OSError, subprocess.SubprocessError):
        return
    if not install:
        return
    vcvars = Path(install[0]) / "VC" / "Auxiliary" / "Build" / "vcvarsall.bat"
    if not vcvars.is_file():
        return
    version_file = vcvars.parent / "Microsoft.VCToolsVersion.default.txt"
    identity = [str(vcvars), str(vcvars.stat().st_mtime_ns),
                version_file.read_text(errors="replace").strip() if version_file.is_file() else ""]
    identity += [f"{name}={upper.get(name, '')}" for name in _MSVC_INPUTS]
    # vcvarsall picks the newest Windows SDK installed, which can change without Visual Studio changing.
    sdk_include = Path(programs) / "Windows Kits" / "10" / "Include"
    identity += sorted(child.name for child in sdk_include.iterdir()) if sdk_include.is_dir() else []
    entry = cache / (hashlib.sha256("\n".join(identity).lower().encode("utf-8")).hexdigest()[:20] + ".json")
    changes = None
    try:
        changes = json.loads(entry.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        pass
    if not isinstance(changes, dict):
        try:
            # As MsvcEnvironment.load does: `cmd /u` makes `set` print UTF-16, so values outside the OEM code page survive.
            listing = subprocess.run(f'cmd /u /c ""{vcvars}" x64 >nul 2>&1 && set"', env=environment,
                                     capture_output=True, timeout=120, check=False).stdout.decode("utf-16-le", errors="replace")
        except (OSError, subprocess.SubprocessError):
            return
        changes = {}
        for line in listing.split("\r\n"):
            separator = line.find("=")
            if separator > 0 and upper.get(line[:separator].upper()) != line[separator + 1:]:
                changes[line[:separator]] = line[separator + 1:]
        if not changes.get("VCINSTALLDIR"):
            return
        try:
            cache.mkdir(parents=True, exist_ok=True)
            temporary = entry.with_suffix(f".{os.getpid()}.tmp")
            temporary.write_text(json.dumps(changes), encoding="utf-8")
            os.replace(temporary, entry)
        except OSError:
            pass
    for name, value in changes.items():
        # One spelling per variable: os.environ copies are upper case on Windows, vcvarsall prints "Path".
        for existing in [key for key in environment if key.upper() == name.upper() and key != name]:
            del environment[existing]
        environment[name] = value


def main() -> int:
    project_root = Path(
        os.environ.get("EXOSUIT_PROJECT_ROOT") or Path(__file__).resolve().parent.parent
    ).expanduser().resolve()
    if sys.argv[1:] == ["--prepare-msvc-environment"]:
        prepare_msvc_environment(project_root)
        return 0
    try:
        return run_cli(project_root, sys.argv[1:])
    except RuntimeError as error:
        print(error, file=sys.stderr)
        return 127


if __name__ == "__main__":
    raise SystemExit(main())
