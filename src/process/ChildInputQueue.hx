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
	var stopped = false;
	/** Whether the writer is using the input (writing or closing it), set with taking the work from the queue. */
	var busy = false;
	var finished = false;
	var failure:Null<String> = null;

	public function new(input:ChildInput)
		this.input = input;

	/** Queues the range: answers `length`, or 0 while the queue is full. Throws when the input is closed or a write failed. */
	public function write(bytes:Bytes, offset:Int, length:Int):Int {
		if (length == 0) return 0;
		mutex.acquire();
		var refusal = failure ?? (closing || stopped ? "Could not write to process: its input is closed" : null);
		if (refusal != null) {
			mutex.release();
			throw refusal;
		}
		if (queued > 0 && queued + length > LIMIT) {
			mutex.release();
			return 0;
		}
		ranges.push(bytes.sub(offset, length));
		queued += length;
		var start = !started;
		started = true;
		mutex.release();
		if (start) core.Threads.start("exo.process.stdin", run);
		wake.release();
		return length;
	}

	/** Closes the input once what is queued is written. */
	public function close():Void {
		mutex.acquire();
		if (closing || stopped) {
			mutex.release();
			return;
		}
		closing = true;
		var running = started;
		mutex.release();
		if (running) wake.release() else input.close();
	}

	/**
		Drops what is queued and ends the writer, for a child that is going away. Answers at once whether the writer is
		off the input (idle, ended or never started), after which the child may be closed; otherwise waits up to `seconds`
		for it to leave, which a write leaves once the caller has ended the child.
	**/
	public function stop(seconds:Float):Bool {
		mutex.acquire();
		var signal = started && !stopped;
		stopped = true;
		ranges.resize(0);
		queued = 0;
		var off = !busy || finished;
		mutex.release();
		if (signal) wake.release();
		if (off) return true;
		if (!ended.wait(seconds)) {
			mutex.acquire();
			off = !busy;
			mutex.release();
			return off;
		}
		ended.release();
		return true;
	}

	function run():Void {
		while (true) {
			wake.wait();
			mutex.acquire();
			if (stopped) {
				mutex.release();
				break;
			}
			var range = ranges.shift();
			var close = range == null && closing;
			busy = range != null || close;
			mutex.release();
			if (range != null) {
				var error = switch input.write(range, 0, range.length) {
					case Err(error): "Could not write to process: " + error.describe();
					default: null;
				}
				mutex.acquire();
				busy = false;
				queued -= range.length;
				if (error != null && failure == null) {
					failure = error;
					ranges.resize(0);
					queued = 0;
				}
				mutex.release();
			} else if (close) {
				input.close();
				break;
			}
		}
		mutex.acquire();
		busy = false;
		finished = true;
		mutex.release();
		ended.release();
	}
}
#end
