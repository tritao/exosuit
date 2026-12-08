package process;

#if !wasm
import std.process.Command;
#end

class ProcessManager {
	final owned:Array<OwnedProcess> = [];

	public final available:Bool;

	public function new(available:Bool = true) this.available = available;

	public function start(executable:String, arguments:Array<String>, cwd:String = "", ?environment:Map<String, String>):OwnedProcess {
		if (!available) throw "Processes are unavailable on this host";
		#if wasm
		throw "Processes are unavailable on this host";
		#else
		var command = new Command(executable).args(arguments).stdin(Pipe).stdout(Pipe).stderr(Pipe).group();
		if (cwd != "") command.directory(cwd);
		if (environment != null)
			for (key => value in environment) command.env(key, value);
		var child = ChildProcesses.start(command);
		var process = new OwnedProcess(child);
		owned.push(process);
		return process;
		#end
	}

	/** True on Windows when `executable` is a `.cmd` or `.bat` batch shim. */
	public static function isWindowsBatch(executable:String):Bool {
		if (Sys.systemName() != "Windows" || executable == null) return false;
		var lower = executable.toLowerCase();
		return StringTools.endsWith(lower, ".cmd") || StringTools.endsWith(lower, ".bat");
	}

	static function quoteBatchArg(value:String):String {
		if (value == null) throw "Null Windows batch launch argument";
		for (i in 0...value.length) {
			var c = StringTools.fastCodeAt(value, i);
			// Reject characters cmd.exe interprets even inside double quotes or that break command framing.
			if (c == 0 || c == 10 || c == 13 || c == 34 || c == 37 || c == 33)
				throw "Unsafe character in Windows batch launch argument";
		}
		return '"' + value + '"';
	}

	/**
	 * Starts a Windows `.cmd`/`.bat` shim via `cmd.exe /d /s /c "call ..."`, preventing AutoRun interference
	 * and `cmd.exe` multi-quote stripping when both the shim path and arguments contain spaces.
	 */
	public function startBatch(executable:String, arguments:Array<String>, cwd:String = "", ?environment:Map<String, String>):OwnedProcess {
		if (!available) throw "Processes are unavailable on this host";
		#if wasm
		throw "Processes are unavailable on this host";
		#else
		var parts = ["call", quoteBatchArg(executable)];
		for (arg in arguments) parts.push(quoteBatchArg(arg));
		var command = Command.shell(parts.join(" ")).stdin(Pipe).stdout(Pipe).stderr(Pipe).group();
		if (cwd != "") command.directory(cwd);
		if (environment != null)
			for (key => value in environment) command.env(key, value);
		var child = ChildProcesses.start(command);
		var process = new OwnedProcess(child);
		owned.push(process);
		return process;
		#end
	}

	public function release(process:OwnedProcess):Bool {
		if (!owned.remove(process)) return false;
		process.dispose();
		return true;
	}

	public function shutdown():Void {
		var index = owned.length;
		while (index > 0) {
			index--;
			owned[index].dispose();
		}
		owned.truncate(0);
	}

	public function activeCount():Int return owned.length;
}
