package process;

#if !wasm
import haxe.io.Bytes;
import std.process.ChildInput;
import sys.thread.Lock;
import sys.thread.Mutex;

/**
	A child's standard input written from a thread of its own, so the thread that writes (the UI loop) never waits for the
	child to read. `ChildProcesses.write` waits while the pipe is full, and a child busy writing a large answer does not
	read its input: a language server answering with a big response while Exosuit sent it a large document would leave
	both waiting on each other, the UI frozen.

	`write` copies the range into a queue and answers at once: all of it, or 0 while `LIMIT` bytes already wait, which
	callers treat as a full pipe and retry. The writer thread starts with the first write. `close` closes the input after
	what is queued; a failed write is thrown by the next `write`.
**/
class ChildInputQueue {
	/** Bytes queued and not yet written above which `write` takes nothing (one range larger than this is still taken alone). */
	public static inline final LIMIT = 8 * 1024 * 1024;

	final input:ChildInput;
	final mutex = new Mutex();
	/** Released once per queued range and once for `close` or `stop`: the writer handles one of them per release. */
	final wake = new Lock();
	/** Released when the writer thread ends. */
	final ended = new Lock();
	final ranges:Array<Bytes> = [];
	var queued = 0;
	var started = false;
	var closing = false;
	var closed = false;
	var stopped = false;
	/** Whether the writer is using the input (writing or closing it), set with taking the work from the queue. */
	var busy = false;
	var finished = false;
	var failure:Null<String> = null;
	/** Deferred cleanup (e.g. closing the child handle) handed to the writer when `stop` did not wait for it to finish. */
	var onStopped:Null<Void->Void> = null;

	public function new(input:ChildInput)
		this.input = input;

	/** Queues the range: answers `length`, or 0 while the queue is full. Throws when the input is closed or a write failed. */
	public function write(bytes:Bytes, offset:Int, length:Int):Int {
		if (length == 0) return 0;
		// Validate and copy the slice before acquiring the mutex so bad bounds never deadlock it.
		var slice = bytes.sub(offset, length);
		var start = false;
		var refusal:Null<String> = null;
		var full = false;
		mutex.acquire();
		try {
			refusal = failure ?? (closing || stopped || closed ? "Could not write to process: its input is closed" : null);
			if (refusal == null) {
				if (queued > 0 && queued + length > LIMIT) {
					full = true;
				} else {
					ranges.push(slice);
					queued += length;
					start = !started;
					started = true;
				}
			}
		} catch (error:Dynamic) {
			mutex.release();
			throw error;
		}
		mutex.release();
		if (refusal != null) throw refusal;
		if (full) return 0;
		if (start) {
			try {
				core.Threads.start("exo.process.stdin", run);
			} catch (error:Dynamic) {
				var closeNow = false;
				mutex.acquire();
				started = false;
				if (ranges.remove(slice)) queued = queued > length ? queued - length : 0;
				if (closing && !closed && !stopped) {
					closed = true;
					closeNow = true;
				}
				mutex.release();
				if (closeNow) try input.close() catch (_:Dynamic) {}
				throw error;
			}
		}
		wake.release();
		return length;
	}

	/** Closes the input once what is queued is written. */
	public function close():Void {
		mutex.acquire();
		if (closing || stopped || closed) {
			mutex.release();
			return;
		}
		closing = true;
		var running = started;
		if (!running) closed = true;
		mutex.release();
		if (running) wake.release() else input.close();
	}

	/**
		Drops what is queued and ends the writer, for a child that is going away. Answers at once whether the writer is
		off the input (idle, ended or never started), after which the child may be closed; otherwise waits up to `seconds`
		for it to leave. When `onDeferred` is given and the writer is still busy after `seconds`, hands `onDeferred` to the
		writer thread to run once it exits, so the caller neither stalls nor leaks the child's handles.
	**/
	public function stop(seconds:Float, ?onDeferred:Void->Void):Bool {
		mutex.acquire();
		var signal = started && !stopped;
		stopped = true;
		ranges.truncate(0);
		queued = 0;
		var off = !busy || finished;
		if (!off && seconds <= 0 && onDeferred != null) onStopped = onDeferred;
		mutex.release();
		if (signal) wake.release();
		if (off) return true;
		if (seconds <= 0) return false;
		if (!ended.wait(seconds)) {
			mutex.acquire();
			off = !busy || finished;
			if (!off && onDeferred != null) onStopped = onDeferred;
			mutex.release();
			return off;
		}
		ended.release();
		return true;
	}

	function run():Void {
		try {
			while (true) {
				wake.wait();
				mutex.acquire();
				if (stopped) {
					mutex.release();
					break;
				}
				var range = ranges.shift();
				var closeNow = range == null && closing && !closed;
				if (closeNow) closed = true;
				busy = range != null || closeNow;
				mutex.release();
				if (range != null) {
					var error:Null<String> = null;
					try {
						switch input.write(range, 0, range.length) {
							case Err(err): error = "Could not write to process: " + err.describe();
							default:
						}
					} catch (ex:Dynamic) {
						error = "Could not write to process: " + Std.string(ex);
					}
					mutex.acquire();
					busy = false;
					queued = queued > range.length ? queued - range.length : 0;
					if (error != null && failure == null) {
						failure = error;
						ranges.truncate(0);
						queued = 0;
					}
					var stopNow = stopped;
					mutex.release();
					if (stopNow) break;
				} else if (closeNow) {
					try input.close() catch (_:Dynamic) {}
					break;
				}
			}
		} catch (_:Dynamic) {}
		var deferred:Null<Void->Void> = null;
		mutex.acquire();
		busy = false;
		finished = true;
		closed = true;
		deferred = onStopped;
		onStopped = null;
		mutex.release();
		ended.release();
		if (deferred != null) try deferred() catch (_:Dynamic) {}
	}
}
#end
