package process;

#if !wasm
import std.process.Child;
#end
import haxe.io.Bytes;

#if wasm
/** Browser hosts cannot create subprocesses; keep the shared ownership surface available. */
class OwnedProcess {
	public final id:Int;
	@:allow(process.ProcessManager)
	function new(id:Int) { this.id = id; throw "Processes are unavailable on this host"; }
	public function state():Int return ProcessState.INVALID;
	public function running():Bool return false;
	public function exited():Bool return false;
	public function exitStatus():Int return -1;
	public function readStdout():String return "";
	public function readStderr():String return "";
	public function readStdoutBytes():Bytes return Bytes.alloc(0);
	public function readStderrBytes():Bytes return Bytes.alloc(0);
	public function writeStdin(data:String):Int { throw "Processes are unavailable on this host"; }
	public function writeBytes(bytes:Bytes, offset:Int, length:Int):Int { throw "Processes are unavailable on this host"; }
	public function closeStdin():Bool return false;
	public function cancel():Bool return false;
	public function dispose():Void {}
}
#else
class OwnedProcess {
	public final id:Int;
	static var nextId:Int = 1;
	final child:Child;
	final stdout = new ProcessTextStream();
	final stderr = new ProcessTextStream();
	final stdoutBytes = new ProcessByteStream();
	final stderrBytes = new ProcessByteStream();
	var disposed:Bool = false;

	@:allow(process.ProcessManager)
	function new(child:Child) {
		this.id = nextId++;
		this.child = child;
	}

	public function state():Int
		return disposed ? ProcessState.INVALID : (ChildProcesses.exitCode(child) < 0 ? ProcessState.RUNNING : ProcessState.EXITED);

	public function running():Bool
		return state() == ProcessState.RUNNING;

	public function exited():Bool
		return state() == ProcessState.EXITED;

	public function exitStatus():Int
		return disposed ? -1 : ChildProcesses.exitCode(child);

	public function readStdout():String
		return disposed ? "" : stdout.read(child, false);

	public function readStderr():String
		return disposed ? "" : stderr.read(child, true);

	/** Use instead of the text API when output is a binary or NUL-delimited protocol. */
	public function readStdoutBytes():Bytes
		return disposed ? Bytes.alloc(0) : stdoutBytes.read(child);

	public function readStderrBytes():Bytes
		return disposed ? Bytes.alloc(0) : stderrBytes.read(child, true);

	/** Returns the UTF-8 bytes accepted (ChildProcesses.write: all of them, once the child has room). */
	public function writeStdin(data:String):Int {
		var bytes = Bytes.ofString(data);
		return writeBytes(bytes, 0, bytes.length);
	}

	public function writeBytes(bytes:Bytes, offset:Int, length:Int):Int {
		if (disposed) throw "process is disposed";
		return ChildProcesses.write(child.stdin, bytes, offset, length);
	}

	public function closeStdin():Bool {
		if (disposed) return false;
		ChildProcesses.closeInput(child);
		return true;
	}

	public function cancel():Bool {
		if (disposed) return false;
		child.terminate();
		return true;
	}

	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		child.close();
	}
}

#end
