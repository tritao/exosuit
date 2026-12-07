package language;

import build.HashLinkPath;
import build.HaxeonSdk;
import haxe.io.Path;
import process.OwnedProcess;
import process.ProcessManager;
import sys.FileSystem;

/**
	Starts a Haxeon checkout's language server without `haxeon lsp` in between.

	On Windows `haxeon lsp` runs the server with Sys.command (`cmd.exe /c hl.exe <checkout>/out/tools/LspMain-<key>.hl
	--stdlib=<stdlib>`) and waits for it: an 89 MB CLI and a cmd.exe live as long as the server does. Instead the launcher asks
	that CLI once for the server's bytecode, `haxeon dev tool-path LspMain` (which builds it when the tool cache has none, as
	`haxeon lsp` would), and then starts the SDK's VM on it with the SDK's standard library and native library folders, which is
	the command `haxeon lsp` runs. The question takes the CLI's start and a digest of the compiler's sources (about 1.5 s), so it
	runs as a child the client polls, not on the UI thread.

	Only a checkout's SDK with no compiler program is handled (`haxeon-sdk.toml` names a source, and the SDK's bin folder has
	neither `haxeon-aot` nor `haxeon-compiler.hl`): `haxeon lsp` runs a current compiler program's `lsp` role in place of
	LspMain (HaxeonCli.runCompilerRole), and only the CLI can tell whether one is current, so with one present the command is
	started as given. When the question fails, the launch falls back to the command as given.
**/
class LanguageServerLauncher {
	/** How long the CLI may take to name (or first build) the server before the launch falls back to `haxeon lsp`. */
	public static inline final RESOLVE_TIMEOUT = 300.0;
	static inline final MAX_STDERR_BYTES = 16 * 1024;
	static inline final IO_STEPS = 16;

	/** The command to start, once `done`: the direct one, or the one given when finding it failed. */
	public var command(default, null):Array<String>;
	/** Variables the command needs on top of the editor's own (the VM's native library folders on PATH), or null. */
	public var environment(default, null):Null<Map<String, String>>;
	/** Why the direct launch was not used, when it was not. */
	public var fallback(default, null):String = "";
	public var done(default, null):Bool = false;

	final haxeon:String;
	final sdk:String;
	var child:Null<OwnedProcess>;
	var processes:Null<ProcessManager>;
	var output:String = "";
	var errors:String = "";
	var deadline:Float = 0;

	function new(given:Array<String>, haxeon:String, sdk:String) {
		command = given.copy();
		this.haxeon = haxeon;
		this.sdk = sdk;
	}

	/** A launcher for `command` when it is `<checkout SDK>/bin/haxeon(.exe) lsp` on Windows, else null (start it as given). */
	public static function forCommand(command:Array<String>, windows:Bool):Null<LanguageServerLauncher> {
		if (!windows || command.length != 2 || command[1] != "lsp" || Sys.getEnv("EXOSUIT_HAXEON_LSP_VIA_CLI") == "1") return null;
		var executable = command[0], name = Path.withoutDirectory(executable).toLowerCase();
		if (name != "haxeon.exe" && name != "haxeon") return null;
		var directory = Path.directory(executable);
		if (directory.length == 0) return null;
		var sdk = Path.directory(directory);
		if (!FileSystem.exists(Path.join([sdk, "haxeon-sdk.toml"]))) return null;
		// AotCompiler.program's candidates: `haxeon lsp` may run one of them instead of LspMain.
		if (FileSystem.exists(HashLinkPath.executable(sdk, "haxeon-aot")) || FileSystem.exists(Path.join([directory, "haxeon-compiler.hl"])))
			return null;
		try {
			if (HaxeonSdk.source(sdk) == null) return null;
		} catch (_:Dynamic) return null;
		return new LanguageServerLauncher(command, executable, sdk);
	}

	/** Asks the CLI for the server's bytecode; `poll` then reports when the command is known. */
	public function begin(processes:ProcessManager, cwd:String, now:Float):Void {
		if (done || child != null) return;
		this.processes = processes;
		deadline = now + RESOLVE_TIMEOUT;
		try child = processes.start(haxeon, ["dev", "tool-path", "LspMain"], cwd) catch (error:Dynamic) giveUp("could not run " + haxeon + ": " + Std.string(error));
	}

	/** True once `command` is final. */
	public function poll(now:Float):Bool {
		if (done) return true;
		var running = child;
		if (running == null) return done;
		drain(running, IO_STEPS);
		if (running.exited()) {
			drain(running, -1);
			var status = running.exitStatus(), stderr = errors;
			release();
			if (status != 0) { giveUp('`haxeon dev tool-path LspMain` exited $status' + (stderr.length > 0 ? ": " + StringTools.trim(stderr) : "")); return true; }
			var bytecode = lastLine(output);
			if (bytecode == null || !StringTools.endsWith(bytecode, ".hl") || !FileSystem.exists(bytecode)) {
				giveUp("`haxeon dev tool-path LspMain` named no server bytecode");
				return true;
			}
			try finish(bytecode) catch (error:Dynamic) giveUp(Std.string(error));
			return true;
		}
		if (now >= deadline) giveUp('`haxeon dev tool-path LspMain` took longer than ${Std.int(RESOLVE_TIMEOUT)} s');
		return done;
	}

	/** Drains stdout and stderr so a verbose first build of LspMain never fills and deadlocks its Windows pipe. */
	function drain(running:OwnedProcess, maxSteps:Int):Void {
		var step = 0;
		while (maxSteps < 0 || step < maxSteps) {
			var chunk = running.readStdout();
			if (chunk.length == 0) break;
			output += chunk;
			step++;
		}
		step = 0;
		while (maxSteps < 0 || step < maxSteps) {
			var chunk = running.readStderr();
			if (chunk.length == 0) break;
			errors += chunk;
			if (errors.length > MAX_STDERR_BYTES) {
				var cut = errors.length - MAX_STDERR_BYTES;
				if (cut > 0 && errors.charCodeAt(cut) >= 0xdc00 && errors.charCodeAt(cut) <= 0xdfff) cut++;
				errors = errors.substring(cut);
			}
			step++;
		}
	}

	/** Stops the question (the client stopped first). */
	public function cancel():Void {
		var running = child;
		if (running != null) running.cancel();
		release();
	}

	function finish(bytecode:String):Void {
		var vm = HashLinkPath.executable(sdk);
		if (!FileSystem.exists(vm)) throw "the SDK has no VM at " + vm;
		var separator = Sys.systemName() == "Windows" ? ";" : ":", inherited = Sys.getEnv("PATH");
		var path = [for (directory in HashLinkPath.libraryPath(sdk)) Path.normalize(directory)].join(separator);
		command = [vm, bytecode, "--stdlib=" + HaxeonSdk.stdlib(sdk)];
		environment = ["PATH" => inherited == null || inherited.length == 0 ? path : path + separator + inherited];
		done = true;
	}

	function giveUp(reason:String):Void {
		release();
		fallback = reason;
		done = true;
	}

	function release():Void {
		var running = child, owner = processes;
		child = null;
		if (running != null && owner != null) owner.release(running);
	}

	static function lastLine(text:String):Null<String> {
		var lines = StringTools.replace(text, "\r", "").split("\n"), index = lines.length;
		while (index > 0) {
			index--;
			var line = StringTools.trim(lines[index]);
			if (line.length > 0) return line;
		}
		return null;
	}
}
