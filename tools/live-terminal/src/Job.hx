import std.json.Json;
import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;

/** One use of a live terminal: text to submit, or (`hold`) a command that needs the terminal to itself. */
class Job {
	public final id:String;
	public final hold:Bool;
	public final tag:String;
	public final high:Bool;
	public final text:String;
	public final timeout:Float;
	public final enqueued:Float;
	/** Seconds spent, as the next job, waiting for the terminal to become quiet. Its turn in the queue does not count. */
	public final waited:Float;

	public function new(id:String, hold:Bool, tag:String, high:Bool, text:String, timeout:Float, enqueued:Float,
			waited:Float = 0.0) {
		this.id = id;
		this.hold = hold;
		this.tag = tag;
		this.high = high;
		this.text = text;
		this.timeout = timeout;
		this.enqueued = enqueued;
		this.waited = waited;
	}

	public function waitedMore(seconds:Float):Job
		return new Job(id, hold, tag, high, text, timeout, enqueued, waited + seconds);

	public function toJson():JsonValue
		return JsonValue.Object(JsonObject.of([
			new JsonField("id", JsonValue.Text(id)),
			new JsonField("hold", JsonValue.Bool(hold)),
			new JsonField("tag", JsonValue.Text(tag)),
			new JsonField("high", JsonValue.Bool(high)),
			new JsonField("text", JsonValue.Text(text)),
			new JsonField("timeout", JsonValue.Number(timeout)),
			new JsonField("enqueued", JsonValue.Number(enqueued)),
			new JsonField("waited", JsonValue.Number(waited))
		]));

	public static function parse(line:String):Null<Job> {
		var value = switch Json.parse(line) {
			case Ok(parsed): parsed.asObject();
			case Err(_): null;
		};
		if (value == null)
			return null;
		var id = value.string("id");
		if (id == null)
			return null;
		return new Job(id, value.bool("hold") ?? false, value.string("tag") ?? "", value.bool("high") ?? false,
			value.string("text") ?? "",
			value.number("timeout") ?? 60.0, value.number("enqueued") ?? 0.0, value.number("waited") ?? 0.0);
	}
}
