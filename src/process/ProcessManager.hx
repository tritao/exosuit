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
