import Exosuit.Quiet;
import std.fs.FileLock;
import std.fs.Files;
import std.fs.Path;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.process.Command;
import std.process.Environment;
import std.text.Numbers;
import std.time.Clock;
import std.time.Instant;

/** How one job ended, as history.jsonl keeps it. */
class Outcome {
	public final id:String;
	public final tag:String;
	public final code:Int;
	public final note:String;
	public final seconds:Float;

	public function new(id:String, tag:String, code:Int, note:String, seconds:Float) {
		this.id = id;
		this.tag = tag;
		this.code = code;
		this.note = note;
		this.seconds = seconds;
	}

	public function toJson():JsonValue
		return JsonValue.Object(JsonObject.of([
			new JsonField("id", JsonValue.Text(id)),
			new JsonField("tag", JsonValue.Text(tag)),
			new JsonField("code", JsonValue.Integer(code)),
			new JsonField("note", JsonValue.Text(note)),
			new JsonField("seconds", JsonValue.Number(seconds)),
			new JsonField("finished", JsonValue.Number(Clock.unixTime()))
		]));

	public static function parse(line:String):Null<Outcome> {
		var value = Pipeline.object(line);
		var id = value?.string("id");
		if (value == null || id == null)
			return null;
		return new Outcome(id, value.string("tag") ?? "", value.int("code") ?? 1, value.string("note") ?? "",
			value.number("seconds") ?? 0.0);
	}
}

/**
	One live terminal's queue and its owner.

	After novus's `gpu run/enqueue/drain`, with two differences. Holds and submissions wait in one queue, so one order covers
	both. Ownership is a kernel file lock (`owner.lock`), not a file whose pid is checked later: the system drops it with
	its process, so nobody can own a terminal after dying. What the lock cannot undo (an emulator still attached, text
	that may have been sent) is written to `owner.json` first, and the next owner settles it before doing anything else.

	Whoever waits also works: a waiting `send` that gets the lock runs the head of the queue, its own job or another's.
**/
class Pipeline {
	public static inline final TIMED_OUT = 124;
	/** Its owner died after the text may have reached the terminal. It is never sent again. */
	public static inline final UNCERTAIN = 125;
	static inline final POLL = 0.1;
	/** A job that waited this long goes before high-priority ones. */
	static inline final STARVED = 90.0;
	static inline final HISTORY_KEPT = 200;
	/** Pause before asking again what just failed or needs a person. */
	static inline final RETRY = 2.0;
	/** Longer than one eviction, which a waiting process may be trying while it holds `owner.lock`. */
	static inline final UNLOCK_WAIT = 45.0;
	/** Holding `owner.lock` this long without cleaning up (`cleanup.lock`) is using the terminal. */
	static inline final IN_USE = 1.0;
	/** Set for a held command: the terminal it runs in turn of. */
	public static inline final HELD = "EXOSUIT_LIVE_TERMINAL_HELD";

	public final ref:String;
	final directory:Path;
	final exosuit:Exosuit;
	final settleMs:Int;

	public function new(root:Path, ref:String, exosuit:Exosuit, settleMs:Int) {
		this.ref = ref;
		this.directory = root.join(ref.replace(":", "-"));
		this.exosuit = exosuit;
		this.settleMs = settleMs;
		switch Files.createDirectory(directory) {
			case Ok():
			case Err(error): throw Exception('$directory: ${error.describe()}');
		}
	}

	public static function object(text:String):Null<JsonObject>
		return switch Json.parse(text) {
			case Ok(value): value.asObject();
			case Err(_): null;
		};

	inline function file(name:String):Path
		return directory.join(name);

	function lines(name:String):Array<String>
		return switch Files.readText(file(name)) {
			case Ok(text): [for (line in text.lines()) if (!line.trim().isEmpty()) line];
			case Err(_): [];
		};

	function replace(name:String, content:Array<JsonValue>):Void {
		switch Files.writeTextAtomic(file(name), [for (value in content) Json.print(value) + "\n"].join("")) {
			case Ok():
			case Err(error): throw Exception('${file(name)}: ${error.describe()}');
		}
	}

	/** Runs `change` as the only process reading and writing the queue and the history. Never without the lock. */
	function exclusively<T>(change:() -> T):T {
		var deadline = Instant.now().after(10.0);
		while (true) {
			switch FileLock.tryAcquire(file("state.lock")) {
				case Ok(lock):
					if (lock != null) {
						defer lock.release();
						return change();
					}
				case Err(error): throw Exception('${file("state.lock")}: ${error.describe()}');
			}
			if (!Instant.now().isBefore(deadline))
				throw Exception('${file("state.lock")} stayed locked for 10 s');
			Clock.sleep(0.01);
		}
	}

	// ---- queue

	public function queue():Array<Job> {
		var jobs:Array<Job> = [];
		for (line in lines("queue.jsonl")) {
			var job = Job.parse(line);
			if (job != null)
				jobs.push(job);
		}
		return jobs;
	}

	public function push(job:Job):Void
		exclusively(() -> replace("queue.jsonl", [for (item in queue().concat([job])) item.toJson()]));

	/** Takes `id` out of the queue; false when it was no longer there. */
	function take(id:String):Bool
		return exclusively(() -> remove(id));

	/** `take` for a caller inside `exclusively`. */
	function remove(id:String):Bool {
		var jobs = queue();
		var kept = [for (job in jobs) if (job.id != id) job];
		if (kept.length == jobs.length)
			return false;
		replace("queue.jsonl", [for (job in kept) job.toJson()]);
		return true;
	}

	function queued(id:String):Bool
		return queue().any(job -> job.id == id);

	/** The next job: the oldest when it is starved, else the oldest high-priority one, else the oldest. */
	public static function next(jobs:Array<Job>, now:Float):Null<Job> {
		if (jobs.length == 0)
			return null;
		if (now - jobs[0].enqueued >= STARVED)
			return jobs[0];
		for (job in jobs)
			if (job.high)
				return job;
		return jobs[0];
	}

	public function history():Array<Outcome> {
		var found:Array<Outcome> = [];
		for (line in lines("history.jsonl")) {
			var outcome = Outcome.parse(line);
			if (outcome != null)
				found.push(outcome);
		}
		return found;
	}

	/** Records how a job ended and takes it out of the queue if it is still there. History first: a death in between leaves
		a queued job with an outcome, which `step` drops, and never a job with neither. **/
	function finish(outcome:Outcome):Outcome {
		exclusively(() -> {
			var all = history();
			all.push(outcome);
			replace("history.jsonl", [for (item in all.slice((all.length - HISTORY_KEPT).max(0))) item.toJson()]);
			_ = remove(outcome.id);
		});
		println('[terminal] ${outcome.id} ${outcome.tag}: ${outcome.note} (code ${outcome.code}, ${Numbers.fixed(outcome.seconds, 1)} s)');
		return outcome;
	}

	function outcomeOf(id:String):Null<Outcome> {
		for (outcome in history())
			if (outcome.id == id)
				return outcome;
		return null;
	}

	// ---- pause: a person wants the terminal

	public function paused():Null<String>
		return switch Files.readText(file("paused")) {
			case Ok(reason): reason.trim();
			case Err(_): null;
		};

	public function pause(reason:String):Result<Void, String>
		return Files.writeTextAtomic(file("paused"), reason).mapErr(error -> error.describe());

	public function resume():Void
		_ = Files.remove(file("paused"));

	// ---- ownership

	/** The recorded owner, and whether a process holds the lock now. A record without a holder is a dead owner's. */
	public function owner():{record:Null<JsonObject>, held:Bool} {
		var held = switch FileLock.tryAcquire(file("owner.lock")) {
			case Ok(lock):
				lock?.release();
				lock == null;
			case Err(_): true;
		};
		var text = Files.readText(file("owner.json"));
		return {record: switch text {
			case Ok(json): object(json);
			case Err(_): null;
		}, held: held};
	}

	/** Forgets what a dead owner left, without its cleanup. False while a living process owns the terminal. */
	public function unlock():Bool {
		var deadline = Instant.now().after(UNLOCK_WAIT);
		var refuse = Instant.now().after(IN_USE);
		while (true) {
			switch FileLock.tryAcquire(file("owner.lock")) {
				case Ok(lock):
					if (lock != null) {
						defer lock.release();
						_ = Files.remove(file("owner.json"));
						return true;
					}
				case Err(_):
			}
			switch FileLock.tryAcquire(file("cleanup.lock")) {
				case Ok(null): refuse = Instant.now().after(IN_USE);
				case Ok(lock): lock?.release();
				case Err(_):
			}
			if (!Instant.now().isBefore(deadline) || !Instant.now().isBefore(refuse))
				return false;
			Clock.sleep(0.01);
		}
	}

	function acquire():Null<FileLock> {
		var lock = switch FileLock.tryAcquire(file("owner.lock")) {
			case Ok(taken): taken;
			case Err(error): throw Exception('${file("owner.lock")}: ${error.describe()}');
		};
		if (lock == null)
			return null;
		try {
			if (settle())
				return lock;
		} catch (error:Exception) {
			lock.release();
			throw error;
		}
		lock.release();
		// Leaves the lock free for a while, for `unlock`.
		Clock.sleep(RETRY);
		return null;
	}

	function record(job:Job, evict:Null<String>):Void
		replace("owner.json", [
			JsonValue.Object(JsonObject.of([
				new JsonField("id", JsonValue.Text(job.id)),
				new JsonField("tag", JsonValue.Text(job.tag)),
				new JsonField("pid", JsonValue.Integer(Environment.id())),
				new JsonField("since", JsonValue.Number(Clock.unixTime())),
				new JsonField("timeout", JsonValue.Number(job.timeout)),
				new JsonField("evict", evict == null ? JsonValue.Null : JsonValue.Text(evict))
			]))
		]);

	/** Finishes what a dead owner left. False when its emulator cannot be evicted yet: the terminal is not free then. */
	function settle():Bool {
		var left = switch Files.readText(file("owner.json")) {
			case Ok(text): object(text);
			case Err(_): return true;
		};
		var id = left?.string("id") ?? "";
		// A job leaves the queue before its text is sent or its command starts: one still queued did nothing yet.
		if (left != null && !queued(id)) {
			println('[terminal] $id: its owner (pid ${left.int("pid") ?? 0}) died; cleaning up');
			var evict = left.string("evict");
			if (evict != null)
				switch cleanUp(evict) {
					case Ok():
					case Err(error):
						println('[terminal] $evict still holds the terminal: $error');
						return false;
				}
			if (outcomeOf(id) == null)
				_ = finish(new Outcome(id, left.string("tag") ?? "", UNCERTAIN, "owner died; not repeated", 0.0));
		}
		_ = Files.remove(file("owner.json"));
		return true;
	}

	/** Evicts a dead owner's emulator, holding `cleanup.lock` so that `unlock` does not take this process for an owner. */
	function cleanUp(evict:String):Result<Void, String> {
		var lock = FileLock.tryAcquire(file("cleanup.lock")).unwrapOr(null);
		defer lock?.release();
		return Emulator.evict(evict);
	}

	// ---- running

	/** Queues `job`, a hold, and completes it. The lock of its own file tells others that its process lives. */
	public function completeHold(job:Job, command:Array<String>, evict:Null<String>):Outcome {
		var waiter = switch FileLock.tryAcquire(waiterFile(job.id)) {
			case Ok(lock): lock;
			case Err(error): throw Exception('${waiterFile(job.id)}: ${error.describe()}');
		};
		if (waiter == null)
			throw Exception('${waiterFile(job.id)} is locked');
		defer {
			waiter.release();
			_ = Files.remove(waiterFile(job.id));
		}
		push(job);
		return complete(job, command, evict);
	}

	inline function waiterFile(id:String):Path
		return file('waiter-$id.lock');

	/** Whether the process of the queued hold `id` ended. Its id would not tell: the system gives it to a new process. */
	function waiterDied(id:String):Bool
		return switch FileLock.tryAcquire(waiterFile(id)) {
			case Ok(lock):
				if (lock != null) {
					lock.release();
					_ = Files.remove(waiterFile(id));
				}
				lock != null;
			case Err(_): false;
		};

	/** Waits for `job`, running whatever is ahead of it, and answers how it ended. */
	public function complete(job:Job, ?command:Array<String>, ?evict:String):Outcome {
		var announced = false;
		while (true) {
			var done = outcomeOf(job.id);
			if (done != null)
				return done;
			if (!step(job.id, command, evict)) {
				if (!announced) {
					announced = true;
					var reason = paused();
					println('[terminal] ${job.id} waits: ${reason != null ? "paused (" + reason + ")" : "the terminal is in use"}');
				}
				Clock.sleep(POLL);
			}
		}
	}

	/** Runs queued jobs until none is left, or one. */
	public function drain(once:Bool):Int {
		var failures = 0;
		while (true) {
			var before = queue();
			if (before.length == 0)
				return failures == 0 ? 0 : 1;
			var head = next(before, Clock.unixTime());
			if (!step(null, null, null)) {
				Clock.sleep(POLL);
				continue;
			}
			if (head != null && (outcomeOf(head.id)?.code ?? 0) != 0)
				failures++;
			if (once)
				return failures == 0 ? 0 : 1;
		}
	}

	/** Runs the head of the queue if the terminal is free and the head may be run here. `mine` is this process's hold. */
	function step(mine:Null<String>, command:Null<Array<String>>, evict:Null<String>):Bool {
		if (paused() != null)
			return false;
		var lock = acquire();
		if (lock == null)
			return false;
		defer lock.release();
		if (mine != null && outcomeOf(mine) == null && !queued(mine)) {
			// Nobody runs it, as this process owns the terminal, and nobody will.
			_ = finish(new Outcome(mine, "", UNCERTAIN, "it left the queue without a result; not repeated", 0.0));
			return true;
		}
		// Chosen while owning the terminal, so no other process can start the same job.
		var job = next(queue(), Clock.unixTime());
		if (job == null)
			return false;
		if (outcomeOf(job.id) != null)
			return take(job.id);
		if (job.hold && (job.id != mine || command == null)) {
			if (!waiterDied(job.id))
				return false;
			_ = finish(new Outcome(job.id, job.tag, UNCERTAIN, "its process ended before its turn", 0.0));
			return true;
		}
		if (job.hold && command != null)
			hold(job, command, evict)
				else return submit(job);
		return true;
	}

	function hold(job:Job, command:Array<String>, evict:Null<String>):Void {
		record(job, evict);
		_ = take(job.id);
		println('[terminal] ${job.id} holds $ref for at most ${Numbers.fixed(job.timeout, 0)} s');
		var start = Instant.now();
		var code = 127;
		var note = "";
		switch new Command(command[0]).args(command.slice(1)).group().env("EXOSUIT_LIVE_TERMINAL",
			ref).env(HELD, ref).status(job.timeout) {
			case Ok(status):
				note = status.describe();
				code = switch status {
					case Exited(value): value;
					case Signaled(signal): 128 + signal;
				};
			case Err(TimedOut):
				note = "timed out and was ended";
				code = TIMED_OUT;
			case Err(error):
				note = error.describe();
		}
		if (evict != null)
			switch Emulator.evict(evict) {
				case Ok(): note += "; " + evict + " evicted";
				case Err(error):
					// The record stays: the terminal is not free, and the next owner tries the eviction again.
					_ = finish(new Outcome(job.id, job.tag, code == 0 ? 1 : code, '$note; $evict NOT evicted: $error',
						start.elapsed()));
					return;
			}
		_ = finish(new Outcome(job.id, job.tag, code, note, start.elapsed()));
		_ = Files.remove(file("owner.json"));
	}

	/** Sends one job's text once the terminal is quiet, and waits until it is quiet again. */
	function submit(job:Job):Bool {
		var start = Instant.now();
		// Not started yet: until the text is sent the job stays queued, so a pause or a death here loses nothing.
		switch exosuit.waitQuiet(ref, 5.0, settleMs) {
			case Ok(Idle):
			case Ok(Busy): return later(job, start, TIMED_OUT, "the terminal never became quiet");
			case Ok(Attention):
				Clock.sleep(RETRY);
				return later(job, start, TIMED_OUT, "the terminal waits for a person");
			case Ok(Ended(state)):
				_ = finish(new Outcome(job.id, job.tag, 1, 'the terminal is $state; nothing was sent',
					start.elapsed()));
				return true;
			case Err(error):
				// exohost may be restarting: nothing was sent, so asking again is safe.
				Clock.sleep(RETRY);
				return later(job, start, 1, error);
		}
		if (paused() != null)
			return false;
		record(job, null);
		if (!take(job.id)) {
			_ = Files.remove(file("owner.json"));
			return true;
		}
		var outcome = switch exosuit.send(ref, job.text) {
			case Err(error): new Outcome(job.id, job.tag, UNCERTAIN, '$error; not repeated', start.elapsed());
			case Ok(): settled(job, start);
		};
		_ = finish(outcome);
		_ = Files.remove(file("owner.json"));
		return true;
	}

	/** Leaves `job` queued for another attempt, or ends it when its attempts together took its timeout. */
	function later(job:Job, start:Instant, code:Int, why:String):Bool {
		var tried = job.waitedMore(start.elapsed());
		if (tried.waited >= job.timeout) {
			_ = finish(new Outcome(job.id, job.tag, code, '$why; nothing was sent', tried.waited));
			return true;
		}
		exclusively(() -> replace("queue.jsonl", [for (item in queue())(item.id == job.id ? tried : item).toJson()]));
		return false;
	}

	function settled(job:Job, start:Instant):Outcome {
		while (start.elapsed() < job.timeout) {
			switch exosuit.waitQuiet(ref, (job.timeout - start.elapsed()).clamp(1.0, 10.0), settleMs) {
				case Ok(Idle): return new Outcome(job.id, job.tag, 0, "sent", start.elapsed());
				case Ok(Attention): return new Outcome(job.id, job.tag, 0, "sent; the terminal waits for a person",
					start.elapsed());
				case Ok(Ended(state)): return new Outcome(job.id, job.tag, 0, 'sent; the terminal is $state',
					start.elapsed());
				case Ok(Busy):
				case Err(error): return new Outcome(job.id, job.tag, UNCERTAIN, 'sent, then $error', start.elapsed());
			}
		}
		return new Outcome(job.id, job.tag, TIMED_OUT, "sent; still running at the timeout", start.elapsed());
	}
}
