import std.fs.Path;
import std.json.Json;
import std.json.JsonValue;
import std.process.Environment;
import std.text.Numbers;
import std.time.Clock;

final USAGE = "Takes turns on a live terminal of the running Exosuit.

usage: haxeon run --project tools/live-terminal -- <command> [options]

  status                         owner, queue and last results
  send [--] TEXT...              queue TEXT, wait for its turn, submit it, wait until the terminal is quiet, show the screen
  enqueue [--] TEXT...           queue TEXT and return; a waiting send or a drain submits it
  drain [--once]                 submit what is queued
  hold [--evict EMU] -- CMD...   run CMD with the terminal to itself, then stop the app on emulator EMU so it lets go
  pause [REASON...]              a person takes the terminal: nothing more is submitted
  resume                         let the queue continue
  unlock                         forget a dead owner whose emulator cannot be evicted
  evict EMU                      stop the app on emulator EMU now (emulator-5586, or emulator-5586@5041 with its adb port)

options
  --terminal t:ID   the terminal (default: $EXOSUIT_LIVE_TERMINAL; never this session's own)
  --workspace ID    its workspace (default: $EXOSUIT_WORKSPACE_ID)
  --tag NAME        who is asking, for status
  --high            go before normal jobs
  --timeout N       seconds a job may take, or wait for a quiet terminal (default 60; hold 600)
  --settle N        milliseconds without output that count as quiet (default 1500)
  --state DIR       where the queues are kept

exit codes: the held command's, 0 ok, 1 failed, 2 usage, 124 timed out, 125 the owner died and the text is not repeated";

function fail(message:String):Int {
	println('live-terminal: $message');
	return 2;
}

function main():Int {
	var arguments = Environment.arguments();
	if (arguments.length == 0 || arguments[0] == "help" || arguments[0] == "--help" || arguments[0] == "-h") {
		println(USAGE);
		return 0;
	}
	var action = arguments[0];
	var terminal = Environment.variable("EXOSUIT_LIVE_TERMINAL");
	var workspace = Environment.variable("EXOSUIT_WORKSPACE_ID");
	var state:Null<String> = null, evict:Null<String> = null;
	var tag = 'pid-${Environment.id()}', high = false, once = false, settle = 1500;
	var timeout = action == "hold" ? 600.0 : 60.0;
	var words:Array<String> = [];
	var index = 1;
	while (index < arguments.length) {
		var argument = arguments[index++];
		if (argument == "--") {
			words = words.concat(arguments.slice(index));
			break;
		}
		if (argument == "--high") {
			high = true;
			continue;
		}
		if (argument == "--once") {
			once = true;
			continue;
		}
		if (!argument.startsWith("--")) {
			words.push(argument);
			continue;
		}
		if (index >= arguments.length)
			return fail('$argument needs a value');
		var value = arguments[index++];
		switch argument {
			case "--terminal": terminal = value;
			case "--workspace": workspace = value;
			case "--tag": tag = value;
			case "--state": state = value;
			case "--evict": evict = value;
			case "--timeout":
				switch Float.parse(value) {
					case Ok(seconds) if (seconds.isFinite() && seconds > 0.0): timeout = seconds;
					case _: return fail('--timeout "$value" is not a number of seconds');
				}
			case "--settle":
				switch Int.parse(value) {
					case Ok(milliseconds) if (milliseconds > 0): settle = milliseconds;
					case _: return fail('--settle "$value" is not a number of milliseconds');
				}
			case _: return fail('unknown option $argument (put -- before text that starts with --)');
		}
	}

	if (action == "evict") {
		if (words.length != 1)
			return fail("evict needs one emulator");
		return switch Emulator.evict(words[0]) {
			case Ok():
				println('[terminal] ${words[0]}: the app was stopped; the service drops the leases it held');
				0;
			case Err(error):
				println('live-terminal: $error');
				1;
		};
	}

	if (terminal == null || !terminal.startsWith("t:") || !terminal.substr(2).split("").all(isIdCharacter))
		return fail("name the terminal with --terminal t:ID");
	if (workspace == null || !workspace.split("").all(isIdCharacter))
		return fail("name the workspace with --workspace ID");
	if (terminal == "t:" + (Environment.variable("EXOSUIT_TERMINAL_ID") ?? "") && action != "status")
		return fail("this is the terminal this program runs in: it would wait for itself");
	if (Environment.variable(Pipeline.HELD) == terminal && ["send", "hold", "drain"].contains(action))
		return fail('a hold around this program already has $terminal, so its turn would never come; use exosuitctl dispatch here, or enqueue');
	var launcher = Exosuit.findLauncher();
	if (launcher == null)
		return fail("scripts/exohost.py was not found above this program or the current directory");
	var root:Path;
	if (state != null)
		root = Path.of(state);
	else {
		var base = Environment.cacheDirectory();
		if (base == null)
			return fail("this user has no cache directory; pass --state");
		root = base.join("Exosuit").join("live-terminal").join(workspace);
	}
	var exosuit = new Exosuit(launcher, workspace);
	var pipeline = new Pipeline(root, terminal, exosuit, settle);

	function job(hold:Bool, text:String):Job {
		var now = Clock.unixTime();
		var id = 'job-${Numbers.fixed(now * 1000.0, 0)}-${Environment.id()}';
		return new Job(id, hold, tag, high, text, timeout, now);
	}

	switch action {
		case "status":
			status(pipeline);
			return 0;
		case "pause":
			return switch pipeline.pause(words.length == 0 ? tag : words.join(" ")) {
				case Ok():
					println("[terminal] paused; what is already running finishes");
					0;
				case Err(error): fail(error);
			};
		case "resume":
			pipeline.resume();
			println("[terminal] resumed");
			return 0;
		case "unlock":
			var unlocked = pipeline.unlock();
			println(unlocked
				? "[terminal] unlocked" : "[terminal] a living process owns the terminal; nothing was changed");
			return unlocked ? 0 : 1;
		case "drain":
			return pipeline.drain(once);
		case "enqueue", "send":
			if (words.length == 0)
				return fail('$action needs text');
			var submitted = job(false, words.join(" "));
			pipeline.push(submitted);
			println('[terminal] ${submitted.id} queued');
			if (action == "enqueue")
				return 0;
			var outcome = pipeline.complete(submitted);
			switch exosuit.screen(terminal, 40) {
				case Ok(text): println(text);
				case Err(error): println('live-terminal: $error');
			}
			return outcome.code;
		case "hold":
			if (words.length == 0)
				return fail("hold needs a command after --");
			if (evict != null && !Emulator.isEmulator(evict))
				return fail('--evict "$evict" is not an emulator (expected emulator-NNNN or emulator-NNNN@ADBPORT)');
			return pipeline.completeHold(job(true, words.join(" ")), words, evict).code;
		case _:
			return fail('unknown command $action');
	}
}

/** Terminal and workspace ids also name directories. */
function isIdCharacter(character:String):Bool
	return character >= "a" && character <= "z" || character >= "A" && character <= "Z" || character >= "0"
		&& character <= "9"
		|| character == "-" || character == "_";

function status(pipeline:Pipeline):Void {
	var now = Clock.unixTime();
	println(pipeline.ref);
	var reason = pipeline.paused();
	if (reason != null)
		println('  paused   $reason');
	var owner = pipeline.owner();
	var record = owner.record;
	if (record != null) {
		var age = Numbers.fixed(now - (record.number("since") ?? now), 0);
		var what =
			'${record.string("tag") ?? ""} (${record.string("id") ?? ""}, pid ${record.int("pid") ?? 0}, $age s)';
		println(owner.held ? '  in use   $what' : '  dead     $what; the next owner cleans up');
	} else
		println(owner.held ? "  in use" : "  free");
	for (job in pipeline.queue())
		println('  queued   ${job.high ? "high " : ""}${job.hold ? "hold " : ""}${job.tag} (${job.id}, ${Numbers.fixed(now - job.enqueued, 0)} s): ${job.text}');
	var done = pipeline.history();
	for (outcome in done.slice((done.length - 5).max(0)))
		println('  done     ${outcome.tag} (${outcome.id}): code ${outcome.code}, ${outcome.note}');
}
