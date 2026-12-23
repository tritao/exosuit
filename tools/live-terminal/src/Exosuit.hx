import std.fs.Files;
import std.fs.Path;
import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.process.Command;
import std.process.Environment;

/** What a wait on the terminal found. */
enum Quiet {
	Idle;
	/** Still printing. */
	Busy;
	/** Quiet, but it asks for a person: text sent now would answer it. */
	Attention;
	Ended(state:String);
}

/**
	The running Exosuit, through exohost's control pipe (`exosuitctl call`). Dispatch input goes to the terminal without
	taking or breaking a viewer's control lease, so a person can keep typing control while the pipeline runs.
**/
class Exosuit {
	final launcher:Path;
	final workspace:String;

	public function new(launcher:Path, workspace:String) {
		this.launcher = launcher;
		this.workspace = workspace;
	}

	/** scripts/exohost.py of the checkout this program was built in, or of the current directory's checkout. */
	public static function findLauncher():Null<Path> {
		for (start in [Environment.programPath(), Files.workingDirectory()]) {
			var at:Null<Path> = start;
			while (at != null) {
				var candidate = at.join("scripts").join("exohost.py");
				if (Files.metadata(candidate).isOk())
					return candidate;
				at = at.parent();
			}
		}
		return null;
	}

	function call(method:String, params:Array<JsonField>, seconds:Float):Result<JsonObject, String> {
		params.push(new JsonField("workspace", JsonValue.Text(workspace)));
		var json = Json.print(JsonValue.Object(JsonObject.of(params)));
		// The JSON is one argument of a program started without a shell: nothing in a job's text is interpreted on the way.
		var command = new Command("python").args([
			launcher.toString(),
			"--ctl",
			"--json",
			"--timeout",
			'${seconds.ceil().toInt()}',
			"call",
			method,
			json
		]);
		return switch command.output(seconds + 20.0) {
			case Err(error): Err('$method: ${error.describe()}');
			case Ok(output):
				var value = switch Json.parse(output.stdoutText().trim()) {
					case Ok(parsed): parsed.asObject();
					case Err(_): null;
				};
				if (!output.succeeded()) {
					var detail = value?.object("error")?.string("message") ?? output.stderrText().trim();
					Err('$method: $detail');
				} else if (value == null) Err('$method: the answer is not JSON');
				else Ok(value);
		};
	}

	/** Waits up to `seconds` for the terminal to print nothing for `settleMs`. */
	public function waitQuiet(ref:String, seconds:Float, settleMs:Int):Result<Quiet, String> {
		var reply = try call("exosuit.dispatch.wait", [
			new JsonField("targets", JsonValue.List([JsonValue.Text(ref)])),
			new JsonField("until",
				JsonValue.List([for (state in ["idle", "exited", "failed", "lost"]) JsonValue.Text(state)])),
			new JsonField("idleAfterMs", JsonValue.Integer(settleMs)),
			new JsonField("timeoutMs", JsonValue.Integer((seconds * 1000).toInt()))
		], seconds + 5.0);
		var matched = reply.array("matched");
		if (matched == null || matched.length == 0)
			return Ok(Busy);
		var found = matched[0].asObject();
		var state = found?.string("state") ?? "unknown";
		if (state != "idle")
			return Ok(Ended(state));
		return Ok((found?.number("attention") ?? 0.0) > 0.0 ? Attention : Idle);
	}

	public function send(ref:String, text:String):Result<Void, String> {
		_ = try call("exosuit.dispatch.send", [
			new JsonField("target", JsonValue.Text(ref)),
			new JsonField("text", JsonValue.Text(text))
		], 15.0);
		return Ok();
	}

	public function screen(ref:String, lines:Int):Result<String, String> {
		var reply = try call("exosuit.dispatch.read", [
			new JsonField("target", JsonValue.Text(ref)),
			new JsonField("limit", JsonValue.Integer(lines)),
			new JsonField("includeScrollback", JsonValue.Bool(false))
		], 15.0);
		return Ok(reply.string("text") ?? "");
	}
}
