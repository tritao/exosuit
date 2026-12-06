package process;

#if !wasm
import haxe.io.Bytes;
import std.process.Child;
import std.process.ChildInput;
import std.process.ChildOutput;
import std.process.Command;

/**
	Exosuit's polling use of std.process: a start that throws, and reads, writes and exits as the numbers its callers poll
	with. Nothing here waits for a child, except a write to a full pipe (see `write`).
**/
class ChildProcesses {
	/** Starts `command`; throws "Could not start process: ..." when it cannot. */
	public static function start(command:Command):Child
		return switch command.spawn() {
			case Ok(child): child;
			case Err(error): throw 'Could not start process: ${error.describe()} ($command)';
		}

	/**
		Starts `command` detached, in a group of its own and with no standard streams, to outlive its `Child`: closing that
		leaves it running. Throws as `start` does.
	**/
	public static function startDetached(command:Command):Child
		return start(command.stdin(Discard).stdout(Discard).stderr(Discard).detached().group());

	/** How `child` ended: -1 while it runs, its exit code, or 128 + the signal that ended it. */
	public static function exitCode(child:Child):Int
		return switch child.exitStatus() {
			case null: -1;
			case Exited(code): code;
			case Signaled(signal): 128 + signal;
		}

	/**
		Reads what `stream` has ready into `buffer` at `offset`, without waiting: how many bytes, -1 at its end (or when it
		is not piped), -2 when none are ready. Throws when the read fails.
	**/
	public static function read(stream:Null<ChildOutput>, buffer:Bytes, offset:Int, length:Int):Int {
		if (stream == null) return -1;
		if (length == 0) return 0;
		return switch stream.readWithin(0, buffer, offset, length) {
			case Ok(0): -1;
			case Ok(count): count;
			case Err(TimedOut): -2;
			case Err(error): throw "Could not read from process: " + error.describe();
		}
	}

	/**
		Gives `input` the range: how many bytes it took, all of them. Throws when the child no longer reads its input, or it
		is closed or not piped.

		std.process has no write that answers early when the pipe is full, so this waits until the child has taken the
		range. On Windows the runtime queues up to 1 MB of input per child, so a short write waits only for a child that
		has left that much unread; on POSIX a pipe holds 64 KB.
	**/
	public static function write(input:Null<ChildInput>, bytes:Bytes, offset:Int, length:Int):Int {
		if (input == null) throw "The process's input is not piped";
		if (length == 0) return 0;
		switch input.write(bytes, offset, length) {
			case Err(error): throw "Could not write to process: " + error.describe();
			default:
		}
		return length;
	}

	/** Closes `child`'s input, when it is piped, so it reads its end. */
	public static function closeInput(child:Child):Void {
		var input = child.stdin;
		if (input != null) input.close();
	}
}
#end
